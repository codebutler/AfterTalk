// WASIVirtualEnvironment+StatusJSON.swift
// AfterTalkGUI
//
// Structured `Encodable` / `JSONEncoder` diagnostic status snapshot for the
// browser desktop shell and automated verification suites, plus the co-located
// `aftertalk_demo_status_json` C-ABI export.

#if os(WASI)

import Foundation
import AfterTalkChat
import AfterTalkClient
import AFPProtocol
import AFPServer
import AppleNetworkAssistant
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import PAPProtocol
import Shared
import TimbuktuProtocol

// MARK: - Explicit JSON `null` Wrapper

/// Encodes `nil` explicitly as JSON `null` rather than omitting the key so
/// the diagnostic snapshot preserves a stable schema for browser consumers.
struct WASIExplicitNull<Value: Encodable>: Encodable {
    let value: Value?

    init(_ value: Value?) {
        self.value = value
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value {
            try container.encode(value)
        } else {
            try container.encodeNil()
        }
    }
}

// MARK: - C-ABI Export

/// Writes a UTF-8 JSON diagnostic snapshot of AfterTalk's live virtual EtherTalk Phase 2 node,
/// frame counters, hosted AFP server, and NBP-discovered devices into `outPtr`.
/// Returns the byte count written, `-1` if uninitialized, or minus the needed size when `outCap` is
/// too small. The peer directory alone can hold several hundred cards from other people.
@_expose(wasm, "aftertalk_demo_status_json")
@_cdecl("aftertalk_demo_status_json")
func aftertalk_demo_status_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard wasiRuntimeReady, let outPtr, outCap > 0 else { return -1 }
    let data: Data = MainActor.assumeIsolated {
        WASIVirtualEnvironment.shared.statusJSONData(appState: wasiAppState)
    }
    guard data.count <= Int(outCap) else { return -Int32(clamping: data.count) }
    data.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: data.count)
    }
    return Int32(data.count)
}

// MARK: - Status Snapshot DTOs & Builder

extension WASIVirtualEnvironment {
    private struct NBPServerSnapshot: Encodable {
        let object: String
        let type: String
        let zone: String
        let network: UInt16
        let node: UInt8
        let socket: UInt8
    }

    private struct SharedVolumeSnapshot: Encodable {
        let name: String
        let path: String
        let volumeID: UInt16
        let isReadOnly: Bool
        let p2pAudience: String
    }

    private struct P2PTrustedPeerSnapshot: Encodable {
        let peerID: String
        let displayName: String
        let fingerprint: String
    }

    private struct P2PDirectoryPeerSnapshot: Encodable {
        let peerID: String
        let displayName: String
        let zoneName: String
        let accessMode: String
        let fingerprint: String
        let status: String
    }

    private struct P2PIncomingRequestSnapshot: Encodable {
        let peerID: String
        let displayName: String
        let note: String
        let fingerprint: String
    }

    private struct SLPServerSnapshot: Encodable {
        let name: String
        let host: String
        let port: UInt16
    }

    private struct ANAMachineSnapshot: Encodable {
        let name: String
        let zone: String
        let address: String
        let statusText: String
        let isScreenLocked: Bool
    }

    private struct ANARemoteWindowSnapshot: Encodable {
        let computerName: String
        let isOpen: Bool
        let isControlMode: Bool
        let frameCount: Int
        let screenWidth: Int
        let screenHeight: Int
        let statusText: String
    }

    private struct WebAudioSnapshot: Encodable {
        let isCapturing: Bool
        let isPlaying: Bool
        let rxFrames: UInt64
        let rxSamples: UInt64
        let txFrames: UInt64
        let txSamples: UInt64
        let lastError: String
    }

    private struct ANAAudioSnapshot: Encodable {
        let isOpen: Bool
        let isStreaming: Bool
        let mode: String
        let sourceIndex: Int32
        let codec: String
        let targetMachineName: String
        let packetsSent: Int
        let packetsReceived: Int
        let txLevel: Double
        let rxLevel: Double
        let statusLine: String
        let webAudio: WebAudioSnapshot
    }

    private struct PrintJobSnapshot: Encodable {
        let id: String
        let title: String
        let fromAddress: String
        let byteCount: Int
        let format: String
        let detail: String
        let outputPath: WASIExplicitNull<String>
        let printerType: String
    }

    private struct PrintServerSnapshot: Encodable {
        let isRunning: Bool
        let isStarting: Bool
        let printerName: String
        let boundAddress: String
        let enableLPR: Bool
        let boundLPRAddress: String
        let boundLPRPort: UInt16
        let statusMessage: String
        let errorMessage: String
        let jobs: [PrintJobSnapshot]
    }

    private struct WebMCPActivitySnapshot: Encodable {
        let clientName: String
        let operation: String
        let detail: String
        let succeeded: Bool
    }

    private struct WebMCPSnapshot: Encodable {
        let isListening: Bool
        let browserSupported: Bool
        let apiVariant: String
        let registeredToolCount: Int
        let statusMessage: String
        let showActivityWindow: Bool
        let activityCount: Int
        let recentActivity: [WebMCPActivitySnapshot]
    }

    private struct TimeServerSnapshot: Encodable {
        let isRunning: Bool
        let isStarting: Bool
        let timeLordRunning: Bool
        let timeLordAddress: String
        let timeLordRequests: UInt64
        let sntpRunning: Bool
        let sntpBoundPort: WASIExplicitNull<UInt16>
        let sntpRequests: UInt64
        let statusMessage: String
        let errorMessage: String
    }

    private struct PPCSnapshot: Encodable {
        let isScanningHosts: Bool
        let hosts: [String]
        let statusMessage: String
        let errorMessage: String
    }

    private struct TimbuktuSnapshot: Encodable {
        let isDiscovering: Bool
        let hosts: [String]
    }

    private struct BrowserSessionDetailSnapshot: Encodable {
        let volumeName: String
        let serverName: String
        let currentPath: String
        let itemCount: Int
        let items: [String]
        let isFocused: Bool
    }

    private struct NetworkMapStatusSnapshot: Encodable {
        let viewMode: String
        let orientation: String
        let nodeCount: Int
        let deviceCount: Int
        let zoneCount: Int
        let activeFabrics: [String]
        let nodeTitles: [String]
        let inspectorOpen: Bool
        let activePulseCount: Int
        let activePeerPulseCount: Int
        let activeLEDCount: Int
        let needsAnimationFrame: Bool
        let totalNodePackets: UInt64
        let totalPeerFlowPackets: UInt64
    }

    private struct DemoStatusSnapshot: Encodable {
        let mac: String
        let nodeAddress: WASIExplicitNull<String>
        let ethTxCount: UInt64
        let ethRxCount: UInt64
        let serverName: String
        let serverRunning: Bool
        let chatRoomRunning: Bool
        let chatRoomPeople: [String]
        let chatRoomMessages: Int
        let fsAccessSupported: Bool
        let sharedVolumes: [SharedVolumeSnapshot]
        let dsiTCPRunning: Bool
        let retroProxyRunning: Bool
        let retroProxyPort: UInt16
        let retroProxyRequests: UInt64
        let retroProxyError: String
        let macIPRunning: Bool
        let macIPGatewayIP: String
        let macIPLeases: Int
        let macIPError: String
        let p2pRunning: Bool
        let p2pPeerID: String
        let p2pPeerCode: String
        let p2pFingerprint: String
        let p2pVirtualNetwork: UInt16
        let p2pDisplayName: String
        let p2pZoneName: String
        let p2pVisibility: String
        let p2pTrustedPeerCount: Int
        let p2pTrustedPeers: [P2PTrustedPeerSnapshot]
        let p2pDirectoryPeerCount: Int
        let p2pDirectoryPeers: [P2PDirectoryPeerSnapshot]
        let p2pIncomingRequestCount: Int
        let p2pIncomingRequests: [P2PIncomingRequestSnapshot]
        let p2pPeerCount: Int
        let p2pRelayCount: Int
        let p2pAutoBridgeState: String
        let p2pActiveAliases: [String: [String]]
        let routerRunning: Bool
        let routerZones: [String]
        let routedFlowCount: Int
        let savedServersCount: Int
        let savedServerNames: [String]
        let currentSchemeIndex: Int
        let appearanceMode: Int32
        let slpServers: [SLPServerSnapshot]
        let selectedChooserService: String
        let mainWindowViewMode: String
        let networkMap: NetworkMapStatusSnapshot
        let webMCP: WASIExplicitNull<WebMCPSnapshot>
        let discoveredServers: [NBPServerSnapshot]
        let discoveredPrinters: [NBPServerSnapshot]
        let allNBPEntries: [NBPServerSnapshot]
        let discoveredRemoteControl: [ANAMachineSnapshot]
        let anaRemoteWindows: [ANARemoteWindowSnapshot]
        let anaAudio: WASIExplicitNull<ANAAudioSnapshot>
        let timeServer: WASIExplicitNull<TimeServerSnapshot>
        let ppc: WASIExplicitNull<PPCSnapshot>
        let timbuktu: WASIExplicitNull<TimbuktuSnapshot>
        let printServer: PrintServerSnapshot
        let browserSessions: [String]
        let browserSessionDetails: [BrowserSessionDetailSnapshot]
        let showServerAddressModal: Bool
        let addressDraftHost: String
        let addressDraftError: String
        let loginServerName: WASIExplicitNull<String>
        let showErrorAlert: Bool
        let errorAlertTitle: String
        let connectionError: String
        let webSerial: WASIWebSerialBridge.StatusSnapshot
    }

    private static func mapNBPServers(_ list: [DiscoveredServer]) -> [NBPServerSnapshot] {
        list.map { s in
            NBPServerSnapshot(
                object: s.object,
                type: s.type,
                zone: s.zone,
                network: s.network,
                node: s.node,
                socket: s.socket
            )
        }
    }

    /// Serializes a JSON diagnostic snapshot for the browser desktop shell and automated tests.
    func statusJSONData(appState: AppState?) -> Data {
        let macStr = Self.virtualMAC.map { String(format: "%02x", $0) }.joined(separator: ":")
        let addrStr = Self.node.address.map { "\($0.network).\($0.node)" }

        let servers = appState?.discovery.nbpServers ?? []
        let printers = appState?.chooserPrinters.printers ?? []
        let allEntries = appState?.discovery.nbp.allEntries ?? []
        let openSessions = appState?.browserSessions.filter(\.isOpen) ?? []

        let sessionDetails = openSessions.map { s in
            BrowserSessionDetailSnapshot(
                volumeName: s.volumeName,
                serverName: s.serverName,
                currentPath: s.currentPath,
                itemCount: s.items.count,
                items: s.items.map(\.name),
                isFocused: appState?._focusedSession === s
            )
        }

        let anaMachines = (appState?.anaService.machines ?? []).map { m in
            ANAMachineSnapshot(
                name: m.endpoint.name,
                zone: m.endpoint.zone,
                address: m.endpoint.addressString,
                statusText: m.statusText,
                isScreenLocked: m.isScreenLocked
            )
        }

        let anaWindows = (appState?.anaService.remoteWindows ?? []).map { w in
            ANARemoteWindowSnapshot(
                computerName: w.computerName,
                isOpen: w.isOpen,
                isControlMode: w.isControlMode,
                frameCount: w.frameCount,
                screenWidth: w.screenWidth,
                screenHeight: w.screenHeight,
                statusText: w.statusText
            )
        }

        let chooserService: String = switch appState?.selectedChooserService {
        case .printers: "printers"
        case .remoteControl: "remoteControl"
        case .chat: "chat"
        default: "appleShare"
        }

        let sharedVolumes = (appState?.fileSharingService.volumes ?? []).map { vol in
            SharedVolumeSnapshot(
                name: vol.name,
                path: vol.path,
                volumeID: appState?.fileSharingService.liveVolumeIDs[vol.id] ?? 0,
                isReadOnly: vol.isReadOnly,
                p2pAudience: vol.p2pAudience.rawValue
            )
        }

        let anaAudioSnap = audioSnapshot(of: appState)

        let retro = appState?.retroProxyService
        let macip = appState?.macIPGatewayService
        let p2p = appState?.p2pService

        let slpServers = (appState?.discovery.slp.servers ?? []).map { s in
            SLPServerSnapshot(name: s.displayName, host: s.host, port: s.port)
        }

        let printServerSnap = printServerSnapshot(of: appState)

        let webMCPSnap = webMCPSnapshot(of: appState)

        let timeServerSnap = timeServerSnapshot(of: appState)

        let ppcSnap: PPCSnapshot? = (appState?.ppcService).map { ppc in
            PPCSnapshot(
                isScanningHosts: ppc.isScanningHosts,
                hosts: ppc.hosts.map(\.name),
                statusMessage: ppc.statusMessage,
                errorMessage: ppc.errorMessage
            )
        }

        let timbuktuSnap: TimbuktuSnapshot? = (appState?.timbuktuService).map { tb2 in
            TimbuktuSnapshot(
                isDiscovering: tb2.isDiscovering,
                hosts: tb2.hosts.map(\.endpoint.name)
            )
        }

        let trustedPeers = (p2p?.snapshot.trustedPeers ?? []).map { peer in
            P2PTrustedPeerSnapshot(peerID: peer.peerID, displayName: peer.displayName, fingerprint: peer.fingerprint)
        }
        let directoryPeers = (p2p?.snapshot.directoryPeers ?? []).map { card in
            P2PDirectoryPeerSnapshot(
                peerID: card.peerID,
                displayName: card.displayName,
                zoneName: card.zoneName,
                accessMode: card.accessMode,
                fingerprint: card.fingerprint,
                status: p2p?.directoryStatus(for: card) ?? ""
            )
        }
        let incomingRequests = (p2p?.snapshot.incomingRequests ?? []).map { req in
            P2PIncomingRequestSnapshot(
                peerID: req.peerID,
                displayName: req.displayName,
                note: req.note,
                fingerprint: req.fingerprint
            )
        }

        let networkMapStatus = networkMapSnapshot(of: appState)

        let effectiveRouterSnap = (appState?.routerService.isRunning == true)
            ? appState?.routerService.snapshot
            : p2p?.autoBridgeRouterSnapshot
        let aliasMap = aliasRanges(of: p2p)
        let routedFlowCount = AppleTalkInterfaceTrafficRegistry.shared.routedFlowSnapshot().peerFlows.count

        let snapshot = DemoStatusSnapshot(
            mac: macStr,
            nodeAddress: WASIExplicitNull(addrStr),
            ethTxCount: Self.ethTxCount,
            ethRxCount: Self.ethRxCount,
            serverName: hostedServerName,
            serverRunning: serverRunning,
            chatRoomRunning: appState?.chatRoomService.isRunning ?? false,
            chatRoomPeople: appState?.chatRoomService.snapshot?.users.map(\.nickname) ?? [],
            chatRoomMessages: appState?.chatRoomService.snapshot?.messageCount ?? 0,
            fsAccessSupported: WASIFSAccessBridge.shared.isSupported,
            sharedVolumes: sharedVolumes,
            dsiTCPRunning: dsiTCPRunning,
            retroProxyRunning: retro?.isHTTPRunning ?? false,
            retroProxyPort: retro?.httpBoundPort ?? 0,
            retroProxyRequests: retro?.httpTotalRequests ?? 0,
            retroProxyError: retro?.httpErrorMessage ?? "",
            macIPRunning: macip?.isRunning ?? false,
            macIPGatewayIP: macip?.gatewayIPDisplay ?? "",
            macIPLeases: macip?.leases.count ?? 0,
            macIPError: macip?.errorMessage ?? "",
            p2pRunning: p2p?.snapshot.isRunning ?? false,
            p2pPeerID: p2p?.snapshot.peerID ?? p2p?.identity?.peerID ?? "",
            p2pPeerCode: p2p?.snapshot.peerCode ?? p2p?.identity?.peerCode ?? "",
            p2pFingerprint: p2p?.snapshot.fingerprint ?? p2p?.identity?.fingerprint ?? "",
            p2pVirtualNetwork: p2p?.snapshot.virtualNetwork ?? p2p?.identity?.defaultVirtualNetwork ?? 0,
            p2pDisplayName: p2p?.computerName() ?? "",
            p2pZoneName: p2p?.buildNodeConfig().zoneName ?? "",
            p2pVisibility: p2p?.visibility.rawValue ?? "",
            p2pTrustedPeerCount: trustedPeers.count,
            p2pTrustedPeers: trustedPeers,
            p2pDirectoryPeerCount: directoryPeers.count,
            p2pDirectoryPeers: directoryPeers,
            p2pIncomingRequestCount: incomingRequests.count,
            p2pIncomingRequests: incomingRequests,
            p2pPeerCount: p2p?.snapshot.connectionStates.count ?? 0,
            p2pRelayCount: p2p?.snapshot.connectedRelayCount ?? 0,
            p2pAutoBridgeState: p2p?.snapshot.autoLANBridgeStatus.state.rawValue ?? "standby",
            p2pActiveAliases: aliasMap,
            routerRunning: effectiveRouterSnap?.isRunning ?? false,
            routerZones: (effectiveRouterSnap?.zones ?? []).map(\.zoneName),
            routedFlowCount: routedFlowCount,
            savedServersCount: appState?.savedServerStore.servers.count ?? 0,
            savedServerNames: (appState?.savedServerStore.servers ?? []).map(\.name),
            currentSchemeIndex: appState?.appearance.schemeIndex ?? 0,
            appearanceMode: appState?.appearance.mode ?? 0,
            slpServers: slpServers,
            selectedChooserService: chooserService,
            mainWindowViewMode: appState?.mainWindowViewMode.rawValue ?? "map",
            networkMap: networkMapStatus,
            webMCP: WASIExplicitNull(webMCPSnap),
            discoveredServers: Self.mapNBPServers(servers),
            discoveredPrinters: Self.mapNBPServers(printers),
            allNBPEntries: Self.mapNBPServers(allEntries),
            discoveredRemoteControl: anaMachines,
            anaRemoteWindows: anaWindows,
            anaAudio: WASIExplicitNull(anaAudioSnap),
            timeServer: WASIExplicitNull(timeServerSnap),
            ppc: WASIExplicitNull(ppcSnap),
            timbuktu: WASIExplicitNull(timbuktuSnap),
            printServer: printServerSnap,
            browserSessions: openSessions.map(\.volumeName),
            browserSessionDetails: sessionDetails,
            showServerAddressModal: appState?.addressDraft.isOpen ?? false,
            addressDraftHost: appState?.addressDraft.tcp.host ?? "",
            addressDraftError: appState?.addressDraft.error ?? "",
            loginServerName: WASIExplicitNull(appState?.login.server?.name),
            showErrorAlert: appState?.showErrorAlert ?? false,
            errorAlertTitle: appState?.errorAlertTitle ?? "",
            connectionError: appState?.connectionError ?? "",
            webSerial: WASIWebSerialBridge.statusSnapshot(appState: appState)
        )

        let encoder = JSONEncoder()
        return (try? encoder.encode(snapshot)) ?? Data("{}".utf8)
    }

    private func audioSnapshot(of appState: AppState?) -> ANAAudioSnapshot? {
        guard let audioCtrl = appState?.anaService.audioController else { return nil }
        let webAudio = WASIWebAudioBridge.shared
        let txLvl = Double(Int((audioCtrl.txLevel * 1000).rounded())) / 1000.0
        let rxLvl = Double(Int((audioCtrl.rxLevel * 1000).rounded())) / 1000.0
        return ANAAudioSnapshot(
            isOpen: audioCtrl.isOpen,
            isStreaming: audioCtrl.isStreaming,
            mode: audioCtrl.selectedMode.rawValue,
            sourceIndex: audioCtrl.sourceIndex,
            codec: audioCtrl.selectedCompression.cliName,
            targetMachineName: audioCtrl.targetMachineName,
            packetsSent: audioCtrl.packetsSent,
            packetsReceived: audioCtrl.packetsReceived,
            txLevel: txLvl,
            rxLevel: rxLvl,
            statusLine: audioCtrl.statusLine,
            webAudio: WebAudioSnapshot(
                isCapturing: webAudio.isCapturing,
                isPlaying: webAudio.isPlaying,
                rxFrames: webAudio.rxFrames,
                rxSamples: webAudio.rxSamples,
                txFrames: webAudio.txFrames,
                txSamples: webAudio.txSamples,
                lastError: webAudio.lastError
            )
        )
    }

    private func printServerSnapshot(of appState: AppState?) -> PrintServerSnapshot {
        let printing = appState?.printSharingService
        let printJobs = (printing?.receivedJobs ?? []).map { j in
            PrintJobSnapshot(
                id: j.id.uuidString,
                title: j.title,
                fromAddress: j.fromAddress,
                byteCount: j.byteCount,
                format: j.format,
                detail: j.detail,
                outputPath: WASIExplicitNull(j.outputPath),
                printerType: j.printerType.rawValue
            )
        }
        return PrintServerSnapshot(
            isRunning: printing?.isRunning ?? false,
            isStarting: printing?.isStarting ?? false,
            printerName: printing?.printerName ?? "",
            boundAddress: printing?.networks.first?.addressText ?? "",
            enableLPR: printing?.enableLPR ?? false,
            boundLPRAddress: printing?.boundLPRAddress ?? "",
            boundLPRPort: printing?.boundLPRPort ?? 0,
            statusMessage: printing?.statusMessage ?? "",
            errorMessage: printing?.errorMessage ?? "",
            jobs: printJobs
        )
    }

    private func webMCPSnapshot(of appState: AppState?) -> WebMCPSnapshot? {
        return (appState?.mcpService).map { mcp in
            WebMCPSnapshot(
                isListening: mcp.isListening,
                browserSupported: mcp.webMCPBrowserSupported,
                apiVariant: mcp.webMCPAPIVariant,
                registeredToolCount: mcp.registeredToolCount,
                statusMessage: mcp.statusMessage,
                showActivityWindow: appState?.mcpService.activityWindow.isOpen ?? false,
                activityCount: mcp.recentActivity.count,
                recentActivity: mcp.recentActivity.prefix(20).map { entry in
                    WebMCPActivitySnapshot(
                        clientName: entry.clientName,
                        operation: entry.operation,
                        detail: entry.detail,
                        succeeded: entry.succeeded
                    )
                }
            )
        }
    }

    private func timeServerSnapshot(of appState: AppState?) -> TimeServerSnapshot? {
        return (appState?.timeServerService).map { ts in
            TimeServerSnapshot(
                isRunning: ts.isRunning,
                isStarting: ts.isStarting,
                timeLordRunning: ts.timeLordRunning,
                timeLordAddress: ts.timeLordNetworks.first?.addressText ?? "",
                timeLordRequests: ts.timeLordRequests,
                sntpRunning: ts.sntpRunning,
                sntpBoundPort: WASIExplicitNull(ts.sntpBoundPort),
                sntpRequests: ts.sntpRequests,
                statusMessage: ts.statusMessage,
                errorMessage: ts.errorMessage
            )
        }
    }

    private func networkMapSnapshot(of appState: AppState?) -> NetworkMapStatusSnapshot {
        let mapSnap = appState?.buildNetworkMapSnapshot()
        let totalNodePackets = mapSnap?.nodes
            .filter { $0.kind != .hub }
            .reduce(UInt64(0)) { $0 &+ $1.packetCounter } ?? 0
        let totalPeerFlowPackets = mapSnap?.peerFlows
            .reduce(UInt64(0)) { $0 &+ $1.packetCounter } ?? 0
        let activePeerPulseCount = appState?.networkMapState.activePulses
            .filter(\.isPeerToPeer).count ?? 0
        return NetworkMapStatusSnapshot(
            viewMode: appState?.mainWindowViewMode.rawValue ?? "map",
            orientation: appState?.networkMapState.orientation.rawValue ?? "topDown",
            nodeCount: mapSnap?.nodes.count ?? 0,
            deviceCount: mapSnap?.deviceCount ?? 0,
            zoneCount: mapSnap?.zoneCount ?? 0,
            activeFabrics: mapSnap?.activeFabrics.map(\.rawValue) ?? [],
            nodeTitles: mapSnap?.nodes.map(\.title) ?? [],
            inspectorOpen: appState?.networkMapState.isInspectorOpen ?? false,
            activePulseCount: appState?.networkMapState.activePulses.count ?? 0,
            activePeerPulseCount: activePeerPulseCount,
            activeLEDCount: appState?.networkMapState.nodeLEDs.count ?? 0,
            needsAnimationFrame: appState?.networkMapState.needsAnimationFrame ?? false,
            totalNodePackets: totalNodePackets,
            totalPeerFlowPackets: totalPeerFlowPackets
        )
    }

    /// The networks of each peer that have other numbers here.
    private func aliasRanges(of p2p: P2PService?) -> [String: [String]] {
        var aliasMap: [String: [String]] = [:]
        if let aliasesByPeer = p2p?.snapshot.activeAliases {
            for (pid, list) in aliasesByPeer {
                aliasMap[pid] = list.map { alias in
                    "\(alias.remoteRange.start)-\(alias.remoteRange.end)->\(alias.localAliasRange.start)-\(alias.localAliasRange.end)"
                }
            }
        }
        return aliasMap
    }

    func statusJSON(appState: AppState?) -> String {
        String(decoding: statusJSONData(appState: appState), as: UTF8.self)
    }
}

#endif
