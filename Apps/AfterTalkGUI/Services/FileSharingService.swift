// FileSharingService.swift
// AfterTalkGUI
//
// In-app AFP 2.x EtherTalk File Sharing server (equivalent to `aft afp serve`).
// Persists server configuration and shared folders across launches, tracks interface
// by stable BSD name, routes through AfterTalk Helper when needed, and records live
// bound runtime interface/address for the Activity panel.

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import SwiftImGui

struct SharedVolumeConfig: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var path: String
    var p2pAudience: AFPP2PAudience

    init(id: UUID = UUID(), name: String, path: String, p2pAudience: AFPP2PAudience = .localLANOnly) {
        self.id = id
        self.name = name
        self.path = path
        self.p2pAudience = p2pAudience
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        p2pAudience = try c.decodeIfPresent(AFPP2PAudience.self, forKey: .p2pAudience) ?? .localLANOnly
    }
}

private struct PersistedFileSharingConfig: Codable {
    var serverName: String
    var selectedInterface: String
    var networkNumber: String
    var localNode: String
    var allowGuest: Bool
    var readOnly: Bool
    var authUsername: String
    var volumes: [SharedVolumeConfig]
    var enableTCP: Bool?
    var tcpPort: String?
    var enableBonjour: Bool?
    var enableSLP: Bool?
    var autoStart: Bool?
}

@MainActor
final class FileSharingService {
    private static let defaultsKey = "AfterTalkGUI.FileSharingConfig.v1"

    @State var serverName: String = Host.current().localizedName ?? "AfterTalk"
    @State var selectedInterface: String = ""
    @State var networkNumber: String = "65280"
    @State var localNode: String = "1"
    @State var enableTCP: Bool = false
    @State var tcpPort: String = "548"
    @State var enableBonjour: Bool = true
    @State var enableSLP: Bool = true
    @State var autoStart: Bool = false
    @State var allowGuest: Bool = true
    @State var readOnly: Bool = false
    @State var authUsername: String = ""
    @State var authPassword: String = ""
    @State var allowChangePassword: Bool = false
    @State var broadcastMessage: String = ""

    @State var volumes: [SharedVolumeConfig] = []
    @State var selectedVolumeIndex: Int32 = -1

    @State var selectedTabIndex: Int32 = 0
    @State var showServerInfo: Bool = true
    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "AppleShare is off."
    @State var broadcastFeedback: String = ""
    @State var errorMessage: String = ""
    @State var connectedClients: Int = 0
    @State var connectedSessions: [AFPServerSessionInfo] = []
    @State var selectedSessionIndex: Int32 = -1

    /// Live bound runtime values captured when the server starts (shown in Server Info).
    var boundInterface: String = ""
    var boundAddress: String = ""
    var boundTCPAddress: String = ""
    var boundTCPPort: UInt16 = 0
    var slpActive: Bool = false
    var startedAt: Date?

    private var serverCore: AFPServerCore?
    private var serverTask: Task<Void, Never>?
    var onServerStateChanged: ((AFPServerCore?) -> Void)?
    var p2pManagerProvider: (() -> P2PManager?)?

    init() {
        loadPersistedConfig()
    }

    func persistConfig() {
        let cfg = PersistedFileSharingConfig(
            serverName: serverName,
            selectedInterface: selectedInterface,
            networkNumber: networkNumber,
            localNode: localNode,
            allowGuest: allowGuest,
            readOnly: readOnly,
            authUsername: authUsername,
            volumes: volumes,
            enableTCP: enableTCP,
            tcpPort: tcpPort,
            enableBonjour: enableBonjour,
            enableSLP: enableSLP,
            autoStart: autoStart
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedFileSharingConfig.self, from: data) else {
            return
        }
        serverName = cfg.serverName
        selectedInterface = cfg.selectedInterface
        networkNumber = cfg.networkNumber
        localNode = cfg.localNode
        allowGuest = cfg.allowGuest
        readOnly = cfg.readOnly
        authUsername = cfg.authUsername
        volumes = cfg.volumes
        enableTCP = cfg.enableTCP ?? false
        tcpPort = cfg.tcpPort ?? "548"
        enableBonjour = cfg.enableBonjour ?? true
        enableSLP = cfg.enableSLP ?? true
        autoStart = cfg.autoStart ?? false
        selectedVolumeIndex = volumes.isEmpty ? -1 : 0
    }

    func addVolume(url: URL) {
        let name = url.lastPathComponent.isEmpty ? "Shared" : url.lastPathComponent
        guard !volumes.contains(where: { $0.path == url.path }) else { return }
        volumes.append(SharedVolumeConfig(name: name, path: url.path))
        selectedVolumeIndex = Int32(volumes.count - 1)
        persistConfig()
    }

    func removeSelectedVolume() {
        let idx = Int(selectedVolumeIndex)
        guard idx >= 0, idx < volumes.count else { return }
        volumes.remove(at: idx)
        if selectedVolumeIndex >= Int32(volumes.count) {
            selectedVolumeIndex = Int32(volumes.count) - 1
        }
        persistConfig()
    }

    func start(
        availableInterfaces: [String],
        useXPC: Bool = false,
        enableAppleTalk: Bool = true,
        allowEphemeralPort: Bool = false
    ) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        broadcastFeedback = ""

        guard !volumes.isEmpty else {
            errorMessage = "Add at least one folder to share before starting AppleShare."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        let useAppleTalk: Bool
        if enableAppleTalk && !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            useAppleTalk = true
        } else if enableAppleTalk, let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
            useAppleTalk = true
        } else if enableTCP {
            interfaceName = ""
            useAppleTalk = false
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let parsedTCPPort = UInt16(tcpPort.trimmingCharacters(in: .whitespaces)) ?? 548
        if enableTCP && parsedTCPPort == 0 && !allowEphemeralPort {
            errorMessage = "Enter a valid TCP port (1–65535)."
            return
        }

        let trimmedUser = authUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !allowGuest && trimmedUser.isEmpty {
            errorMessage = "Disabling guest access requires a username."
            return
        }

        let net = UInt16(networkNumber.trimmingCharacters(in: .whitespaces)) ?? 65280
        let rawNode = Int(localNode.trimmingCharacters(in: .whitespaces)) ?? 1
        let node = UInt8(max(1, min(254, rawNode)))
        let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "AfterTalk"
            : serverName.trimmingCharacters(in: .whitespacesAndNewlines)

        var serverVolumes: [AFPServerVolume] = []
        var nextVolID: UInt16 = 1
        for vol in volumes {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: vol.path, isDirectory: &isDir), isDir.boolValue else {
                errorMessage = "Folder does not exist: \(vol.path)"
                return
            }
            serverVolumes.append(LocalFilesystemVolume(
                name: vol.name,
                volumeID: nextVolID,
                rootPath: URL(fileURLWithPath: vol.path),
                readOnly: readOnly
            ))
            nextVolID += 1
        }

        var users: [AFPServerUser] = []
        if !trimmedUser.isEmpty {
            users.append(AFPServerUser(
                username: trimmedUser,
                password: authPassword,
                canChangePassword: allowChangePassword
            ))
        }
        let userStore: (any AFPServerUserStore)? = (allowChangePassword && !users.isEmpty)
            ? InMemoryAFPUserStore(users: users)
            : nil

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        var config = AFPServerConfig(
            serverName: name,
            interface: interfaceName,
            localNode: node,
            network: net,
            enableAppleTalk: useAppleTalk,
            enableTCP: enableTCP,
            tcpPort: parsedTCPPort,
            enableBonjour: enableBonjour,
            enableSLP: enableSLP,
            supportedUAMs: users.isEmpty ? ["No User Authent"] : AFPServerUAM.allNames,
            allowGuest: allowGuest,
            users: users,
            userStore: userStore
        )
        var volMetaByID: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]
        for (idx, vol) in volumes.enumerated() {
            let vid = UInt16(idx + 1)
            config.volumeAccess[vid] = AFPVolumeAccess(
                guestAllowed: allowGuest,
                guestReadOnly: readOnly,
                p2pAudience: vol.p2pAudience
            )
            volMetaByID[vid] = (vol.name, vol.p2pAudience, readOnly)
        }
        if let mgr = p2pManagerProvider?() {
            let meta = volMetaByID
            config.dynamicAccessResolver = mgr.makeAFPAccessResolver { vid in meta[vid] }
        }

        isStarting = true
        let ifaceLabel = useAppleTalk ? NetworkInterfaceDisplay.shortLabel(for: interfaceName) : "TCP/IP"
        statusMessage = "Starting \"\(name)\" on \(ifaceLabel)..."

        #if os(macOS)
        let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = (useAppleTalk && useXPC)
            ? { @Sendable () throws -> any AppleTalkDatagramIO in XPCDDPDatagramIO() }
            : nil
        #else
        let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = nil
        #endif

        let tcpEnabled = enableTCP
        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let core = try await AFPServerCore(config: config, volumes: serverVolumes, ioFactory: ioFactory)
                await core.setSessionObserver { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let activeCore = self.serverCore else { return }
                        let sessions = await activeCore.sessions()
                        self.connectedSessions = sessions
                        self.connectedClients = sessions.count
                    }
                }
                self.serverCore = core
                self.onServerStateChanged?(core)
                self.startedAt = Date()
                self.boundInterface = interfaceName
                self.boundAddress = useAppleTalk ? "\(net).\(node).250" : "—"
                self.connectedSessions = []
                self.connectedClients = 0

                let statusWatcher = Task { @MainActor [weak self] in
                    await core.waitUntilListening()
                    guard let self, self.serverCore != nil else { return }
                    self.isStarting = false
                    self.isRunning = true
                    self.slpActive = await core.isSLPActive
                    if tcpEnabled {
                        let actualPort = await core.boundTCPPort ?? parsedTCPPort
                        self.boundTCPPort = actualPort
                        let hostIP = DSINetworkAddressHelper.localIPv4Addresses().first ?? "127.0.0.1"
                        self.boundTCPAddress = actualPort == 548 ? hostIP : "\(hostIP):\(actualPort)"
                    } else {
                        self.boundTCPPort = 0
                        self.boundTCPAddress = ""
                    }
                    if tcpEnabled && useAppleTalk {
                        self.statusMessage = "Sharing \"\(name)\" on \(ifaceLabel) & TCP/IP (\(self.boundTCPAddress))"
                    } else if tcpEnabled {
                        self.statusMessage = "Sharing \"\(name)\" on TCP/IP (\(self.boundTCPAddress))"
                    } else {
                        self.statusMessage = "Sharing \"\(name)\" on \(ifaceLabel)"
                    }
                }

                try await core.start()
                statusWatcher.cancel()
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = PlatinumForm.friendlyError(error)
            }

            self.serverCore = nil
            self.onServerStateChanged?(nil)
            self.isStarting = false
            self.isRunning = false
            self.startedAt = nil
            self.boundInterface = ""
            self.boundAddress = ""
            self.boundTCPAddress = ""
            self.boundTCPPort = 0
            self.slpActive = false
            self.connectedSessions = []
            self.connectedClients = 0
            if self.errorMessage.isEmpty {
                self.statusMessage = "AppleShare is off."
            } else {
                self.statusMessage = "AppleShare stopped."
            }
        }
    }

    func sendMessageToClients() {
        let msg = broadcastMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, let core = serverCore, !msg.isEmpty else { return }
        Task { @MainActor [weak self] in
            let delivered = await core.sendServerMessage(msg)
            self?.broadcastFeedback = "Sent message to \(PlatinumForm.plural(delivered, "user"))."
            self?.broadcastMessage = ""
        }
    }

    func broadcastMessage(_ message: String) async -> Int {
        guard isRunning, let core = serverCore else { return 0 }
        let delivered = await core.sendServerMessage(message)
        broadcastFeedback = "Sent message to \(PlatinumForm.plural(delivered, "user"))."
        return delivered
    }

    func disconnectPeer(peerID: String) async {
        guard isRunning, let core = serverCore else { return }
        await core.disconnectPeer(peerID: peerID)
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard let core = serverCore else {
            serverTask?.cancel()
            serverTask = nil
            isStarting = false
            isRunning = false
            boundInterface = ""
            boundAddress = ""
            boundTCPAddress = ""
            boundTCPPort = 0
            statusMessage = "AppleShare is off."
            return
        }
        statusMessage = "Stopping AppleShare..."
        Task {
            await core.stop()
        }
    }

    func stopAndWait(graceSeconds: Int? = nil) async {
        guard let core = serverCore else {
            stop()
            return
        }
        statusMessage = "Stopping AppleShare..."
        if let grace = graceSeconds, grace > 0 {
            await core.stop(grace: .seconds(grace))
        } else {
            await core.stop()
        }
        await serverTask?.value
    }
}
