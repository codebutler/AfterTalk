// AppStateTypes.swift
// AfterTalkGUI
//
// Supporting state enums, models, and window IDs used by AppState.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

/// Active Chooser service tile on the left icon well.
enum ChooserServiceKind: Int32, CaseIterable {
    case appleShare = 0
    case printers = 1
    case remoteControl = 2
    case chat = 3
}

/// Global network access mode for AppleTalk and AFP connections (configured in AppleTalk Control Panel).
enum NetworkAccessMode: Int32, CaseIterable {
    case automatic = 0
    case direct = 1
    case helper = 2

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .direct: return "Direct"
        case .helper: return "AfterTalk Helper"
        }
    }
}

/// Transport mode inside the Server Address dialog.
enum ServerAddressTransport: Int32, CaseIterable {
    case tcp = 0
    case appleTalk = 1
    case ltoUDP = 2
    case aurp = 3
    case tashTalk = 4
}

/// A unified row inside the Chooser's server list.
enum ChooserServerRow {
    case sectionHeader(String)
    case discovered(DiscoveredServer)
    case bonjour(BonjourAFPServer)
    case slp(SLPAFPServer)
    case saved(SavedServer)

    var stableID: String {
        switch self {
        case .sectionHeader(let title):
            return "section:\(title)"
        case .discovered(let s):
            return "disc:\(s.id)"
        case .bonjour(let b):
            return "bonjour:\(b.id)"
        case .slp(let s):
            return "slp:\(s.id)"
        case .saved(let s):
            return "saved:\(s.key)"
        }
    }

    var isSelectable: Bool {
        switch self {
        case .sectionHeader: return false
        case .discovered(let s): return !s.isUnavailable
        case .bonjour(let b): return b.hasCompatibleUAM
        case .slp(let s): return s.hasCompatibleUAM
        case .saved: return true
        }
    }

    var liveDisplayName: String? {
        switch self {
        case .sectionHeader, .saved: return nil
        case .discovered(let s): return s.displayName
        case .bonjour(let b): return b.displayName
        case .slp(let s): return s.displayName
        }
    }
}

/// What tells the AURP tunnels of this computer apart.
struct AURPTunnelID: Equatable {
    /// In lower case.
    let host: String
    let localPort: UInt16
}

/// A server selected for connection
struct ServerSelection {
    enum Transport: Equatable {
        case etherTalk(interface: String, address: AppleTalkAddress)
        case ltoUDP(group: String, port: UInt16, address: AppleTalkAddress)
        case tashTalk(device: String, address: AppleTalkAddress)
        case aurp(peerHost: String, peerPort: UInt16, localPort: UInt16, address: AppleTalkAddress)
        case tcp(host: String, port: UInt16)

        /// The network that leads to the server.
        var network: NetworkTransport {
            switch self {
            case .etherTalk(let interface, _): .appleTalk(PeersLink(interface: interface) ?? EtherTalkLink(interface: interface))
            case .ltoUDP(let group, let port, _): .appleTalk(LToUDPLink(group: group, port: port))
            case .tashTalk(let device, _): .appleTalk(TashTalkLink(device: device))
            case .aurp(let peerHost, let peerPort, let localPort, _):
                .appleTalk(AURPLink(peerHost: peerHost, peerPort: peerPort, localPort: localPort))
            case .tcp(let host, let port): .tcp(host: host, port: port)
            }
        }

        /// The server's AppleTalk address. `nil` for TCP.
        var address: AppleTalkAddress? {
            switch self {
            case .etherTalk(_, let address), .ltoUDP(_, _, let address), .tashTalk(_, let address),
                 .aurp(_, _, _, let address):
                address
            case .tcp: nil
            }
        }

        /// The address as this computer's own AppleTalk networks know it. `nil` for a server behind
        /// an AURP tunnel, which has its own numbering, and for TCP.
        var localAppleTalkAddress: AppleTalkAddress? {
            if case .aurp = self { nil } else { address }
        }

        /// The same way to another AppleTalk address.
        func to(_ address: AppleTalkAddress) -> Transport {
            switch self {
            case .etherTalk(let interface, _): .etherTalk(interface: interface, address: address)
            case .ltoUDP(let group, let port, _): .ltoUDP(group: group, port: port, address: address)
            case .tashTalk(let device, _): .tashTalk(device: device, address: address)
            case .aurp(let peerHost, let peerPort, let localPort, _):
                .aurp(peerHost: peerHost, peerPort: peerPort, localPort: localPort, address: address)
            case .tcp: self
            }
        }
    }

    let name: String
    let transport: Transport
    let bonjourName: String?
    /// The AppleTalk zone it was found in, if known.
    let zone: String?

    init(name: String, transport: Transport, bonjourName: String? = nil, zone: String? = nil) {
        self.name = name
        self.transport = transport
        self.bonjourName = bonjourName
        self.zone = zone
    }

    /// The same server under the name that it gives itself.
    func named(_ name: String) -> ServerSelection {
        ServerSelection(name: name, transport: transport, bonjourName: bonjourName, zone: zone)
    }

    var subtitle: String {
        switch transport {
        case .tcp(let host, let port):
            let hostStr = port == 548 ? host : "\(host):\(port)"
            return "\(hostStr), TCP/IP"
        case .etherTalk(let iface, let addr) where PeerAppleTalkNode.isPeerInterface(iface):
            return "\(addr.network).\(addr.node).\(addr.socket), Peer Sharing"
        case .etherTalk(let iface, let addr):
            return "\(addr.network).\(addr.node).\(addr.socket), AppleTalk (\(iface))"
        case .ltoUDP(let group, let port, let addr):
            return "\(addr.network).\(addr.node).\(addr.socket), LToUDP (\(group):\(port))"
        case .tashTalk(let device, let addr):
            let short = TashTalkConstants.shortDeviceName(for: device)
            return "\(addr.network).\(addr.node).\(addr.socket), TashTalk (\(short))"
        case .aurp(let peerHost, let peerPort, _, let addr):
            return "\(addr.network).\(addr.node).\(addr.socket), AURP (\(peerHost):\(peerPort))"
        }
    }
}

/// Connection metadata tracked per AFPClient for FSKit mounting
struct ClientConnectionContext {
    let selection: ServerSelection
    let username: String
    let password: String
    let isGuest: Bool
    let savePassword: Bool
}

/// State for an open Volume Selection window bound to an authenticated AFPClient
@MainActor
final class VolumeSelectState {
    let client: AFPClient
    let serverName: String
    let machineType: String
    let selection: ServerSelection
    let username: String
    let password: String
    let isGuest: Bool
    let savePassword: Bool
    @State var volumes: [(name: String, hasPassword: Bool)]
    @State var selectedVolumeIndex: Int32
    @State var volumePassword: String
    @State var openDestination: Int32  // 0 = AfterTalk, 1 = macOS Finder
    @State var openReadOnly: Bool
    @State var isLoadingVolumes: Bool = false
    @State var error: String = ""
    @State var isOpen: Bool = true

    init(
        client: AFPClient,
        serverName: String,
        machineType: String,
        selection: ServerSelection,
        username: String = "",
        password: String = "",
        isGuest: Bool = true,
        savePassword: Bool = false,
        volumes: [(name: String, hasPassword: Bool)],
        selectedVolumeIndex: Int32,
        volumePassword: String,
        openDestination: Int32 = 0,
        openReadOnly: Bool = false
    ) {
        self.client = client
        self.serverName = serverName
        self.machineType = machineType
        self.selection = selection
        self.username = username
        self.password = password
        self.isGuest = isGuest
        self.savePassword = savePassword
        self.volumes = volumes
        self.selectedVolumeIndex = selectedVolumeIndex
        self.volumePassword = volumePassword
        self.openDestination = openDestination
        self.openReadOnly = openReadOnly
    }
}

/// Clipboard contents for server-side Copy / Paste between Finder windows
@MainActor
struct FileClipboard {
    let client: AFPClient
    let volumeID: UInt16
    /// Copied items. Each one's `parentDirectoryID` is the folder it was copied from.
    let items: [AFPFileInfo]
}

/// Source window kind for an active in-app drag-and-drop operation.
@MainActor
enum ActiveDragSource {
    case afpBrowser(session: BrowserSession)
    case diskImage(session: DiskImageSession)
}

/// Active cross-window drag payload for dragging items across open Finder, Disk Image, and Network Map windows.
@MainActor
struct ActiveDragPayload {
    let source: ActiveDragSource
    let items: [AFPFileInfo]

    init(source: ActiveDragSource, items: [AFPFileInfo]) {
        self.source = source
        self.items = items
    }

    /// Drag from a Finder window. Each payload item's `parentDirectoryID` is the folder it is in.
    init(sourceSession: BrowserSession, items: [AFPFileInfo]) {
        self.source = .afpBrowser(session: sourceSession)
        self.items = sourceSession.operationItems(items)
    }

    var sourceSession: BrowserSession? {
        if case .afpBrowser(let session) = source { return session }
        return nil
    }

    var sourceDiskImageSession: DiskImageSession? {
        if case .diskImage(let session) = source { return session }
        return nil
    }

    /// Pure summary used by `NetworkMapDropResolver` for live hover highlighting and drop routing.
    var networkMapPayloadSummary: NetworkMapDropPayloadSummary {
        let sourceKind: NetworkMapDropSourceKind = {
            switch source {
            case .afpBrowser: return .inAppAFPItems
            case .diskImage: return .inAppDiskImageItems
            }
        }()
        let droppedItems = items.map { NetworkMapDroppedItem(filename: $0.name, isDirectory: $0.isDirectory) }
        return NetworkMapDropPayloadSummary(source: sourceKind, items: droppedItems)
    }
}

/// Tracks which top-level window was most recently focused (for Cmd+W and menu scoping)
enum FocusedWindowKind {
    case mainWindow
    case networkMapInspector
    case customizeToolbar
    case serverAddress
    case login
    case changePassword
    case anaPassword
    case timbuktuLogin
    case timbuktuFlashNote
    case volumeSelect
    case browser(BrowserSession)
    case diskImage(DiskImageSession)
    case diskImageContentViewer(DiskImageSession)
    case diskImageResourceViewer(DiskImageSession)
    case textViewer(BrowserSession)
    case resourceViewer(BrowserSession)
    case getInfo(GetInfoEntry)
    case connectionInfo(ConnectionInfoEntry)
    case errorAlert
    case cleartextPassword
    case closeDuringTransfer
    case widgetGallery
    case settings
    case appleShareActivity
    case backupActivity
    case printers
    case laserWriterUtility
    case mountedVolumes
    case appleTalkTools
    case routerActivity
    case programLinking
    case scriptEditor
    case helperMonitor
    case p2pActivity
    case retroProxyLog
    case timeActivity
    case chatActivity
    case chatRoom(ChatWindow)
    case netBootActivity
    case arapActivity
    case mcpActivity
    case mcpAgentInstructions
    case anaRemoteScreen(ANARemoteScreenWindow)
    case anaTextChat(ANAChatWindow)
    case timbuktuRemoteScreen(TimbuktuRemoteScreenWindow)
    case setupWizard
    case about
    case updateDialog
    /// Any other dialog, with what Close Window does to it.
    case dialog(id: String, close: @MainActor () -> Void)
}

/// Stable ImGui window IDs so renaming visible titles never breaks focus routing
enum AfterTalkWindowID {
    static let main = "###aftertalk_main"
    static let networkMapInspector = "###network_map_inspector"
    static let networkMapPrintDrop = "###network_map_print_drop"
    static let networkMapVolumePicker = "###network_map_volume_picker"
    static let networkMapDiskImageDrop = "###network_map_diskimage_drop"
    static let networkMapArchiveDrop = "###network_map_archive_drop"
    static let customizeToolbar = "###customize_toolbar"
    static let serverAddress = "###server_address"
    static let login = "###login_dialog"
    static let changePassword = "###change_password"
    static let anaPassword = "###ana_password_modal"
    static let timbuktuLogin = "###timbuktu_auth_modal"
    static let timbuktuFlashNote = "###timbuktu_flashnote_modal"
    static let cleartextPassword = "###cleartext_password"
    static let closeDuringTransfer = "###close_during_transfer"
    static let volumeSelect = "###volume_select"
    static let settings = "###settings"
    static let appleShareActivity = "###appleshare_activity"
    static let backupActivity = "###backup_activity"
    static let printers = "###printers"
    static let laserWriterUtility = "###laserwriter_utility"
    static let mountedVolumes = "###mounted_volumes"
    static let appleTalkTools = "###appletalk_tools"
    static let routerActivity = "###router_activity"
    static let programLinking = "###program_linking"
    static let scriptEditor = "###script_editor"
    static let helperMonitor = "###helper_monitor"
    static let p2pActivity = "###p2p_activity"
    static let retroProxyLog = "###retro_proxy_log"
    static let timeActivity = "###time_activity"
    static let chatActivity = "###chat_activity"
    static let netBootActivity = "###netboot_activity"
    static let arapActivity = "###arap_activity"
    static let mcpActivity = "###mcp_activity"
    static let mcpAgentInstructions = "###mcp_agent_instructions"
    static let setupWizard = "###setup_wizard"
    static let about = "###about_aftertalk"
    static let updateDialog = "###software_update"
    static let hostSwitcher = "###host_switcher"
    static let addRemoteHost = "###add_remote_host"
    static let remoteFolderBrowser = "###remote_folder_browser"
    static let addAdminKey = "###add_admin_key"
    static let trustCertificate = "###trust_certificate"
}

