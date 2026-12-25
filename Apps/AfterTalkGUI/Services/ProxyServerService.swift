// ProxyServerService.swift
// AfterTalkGUI
//
// In-app SMB2/3 proxy (`aft smb serve`) and WebDAV proxy (`aft webdav serve`)
// exposing AFP servers over SMB or WebDAV. Persists non-secret configuration,
// tracks interfaces by BSD name, and prefills only the active stopped tab.

import Foundation
import AFPProtocol
import AppleTalkCore
import SMBServer
import WebDAVServer
import Shared
import SwiftImGui

private struct PersistedProxyConfig: Codable {
    var smbAFPTransport: Int32
    var smbAFPHost: String
    var smbAFPPort: String
    var smbInterface: String
    var smbGuest: Bool
    var smbUsername: String
    var smbBindHost: String
    var smbPort: String
    var smbServerName: String
    var smbReadOnly: Bool

    var davAFPTransport: Int32
    var davAFPHost: String
    var davAFPPort: String
    var davInterface: String
    var davBindHost: String
    var davPort: String
    var davReadOnly: Bool
}

@MainActor
final class ProxyServerService {
    private static let defaultsKey = "AfterTalkGUI.ProxyConfig.v1"

    @State var selectedTabIndex: Int32 = 0

    // MARK: - SMB Proxy State

    @State var smbAFPTransport: Int32 = 0 // 0 = TCP, 1 = EtherTalk
    @State var smbAFPHost: String = ""
    @State var smbAFPPort: String = "548"
    @State var smbInterface: String = ""
    @State var smbGuest: Bool = true
    @State var smbUsername: String = ""
    @State var smbPassword: String = ""
    @State var smbBindHost: String = "127.0.0.1"
    @State var smbPort: String = "4445"
    @State var smbServerName: String = "AfterTalk"
    @State var smbReadOnly: Bool = false
    @State var smbTestMode: Bool = false

    @State var smbRunning: Bool = false
    @State var smbStarting: Bool = false
    @State var smbBoundPort: UInt16 = 0
    @State var smbStatus: String = "Stopped"
    @State var smbError: String = ""

    private var smbServer: SMBServer?
    private var smbTask: Task<Void, Never>?

    // MARK: - WebDAV Proxy State

    @State var davAFPTransport: Int32 = 0 // 0 = TCP, 1 = EtherTalk
    @State var davAFPHost: String = ""
    @State var davAFPPort: String = "548"
    @State var davInterface: String = ""
    @State var davBindHost: String = "127.0.0.1"
    @State var davPort: String = "8080"
    @State var davReadOnly: Bool = false

    @State var davRunning: Bool = false
    @State var davStarting: Bool = false
    @State var davStatus: String = "Stopped"
    @State var davError: String = ""

    private var webdavServer: WebDAVServer?
    private var webdavTask: Task<Void, Never>?

    init() {
        loadPersistedConfig()
    }

    func persistConfig() {
        let cfg = PersistedProxyConfig(
            smbAFPTransport: smbAFPTransport,
            smbAFPHost: smbAFPHost,
            smbAFPPort: smbAFPPort,
            smbInterface: smbInterface,
            smbGuest: smbGuest,
            smbUsername: smbUsername,
            smbBindHost: smbBindHost,
            smbPort: smbPort,
            smbServerName: smbServerName,
            smbReadOnly: smbReadOnly,
            davAFPTransport: davAFPTransport,
            davAFPHost: davAFPHost,
            davAFPPort: davAFPPort,
            davInterface: davInterface,
            davBindHost: davBindHost,
            davPort: davPort,
            davReadOnly: davReadOnly
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedProxyConfig.self, from: data) else {
            return
        }
        smbAFPTransport = cfg.smbAFPTransport
        smbAFPHost = cfg.smbAFPHost
        smbAFPPort = cfg.smbAFPPort
        smbInterface = cfg.smbInterface
        smbGuest = cfg.smbGuest
        smbUsername = cfg.smbUsername
        smbBindHost = cfg.smbBindHost
        smbPort = cfg.smbPort
        smbServerName = cfg.smbServerName
        smbReadOnly = cfg.smbReadOnly

        davAFPTransport = cfg.davAFPTransport
        davAFPHost = cfg.davAFPHost
        davAFPPort = cfg.davAFPPort
        davInterface = cfg.davInterface
        davBindHost = cfg.davBindHost
        davPort = cfg.davPort
        davReadOnly = cfg.davReadOnly
    }

    // MARK: - Prefill from Active Connection or Saved Server (Active Tab Only)

    func prefillActiveTab(
        selection: ServerSelection,
        username: String,
        password: String,
        isGuest: Bool
    ) {
        if selectedTabIndex == 0 {
            guard !smbRunning && !smbStarting else { return }
            switch selection.transport {
            case .tcp(let host, let port):
                smbAFPTransport = 0
                smbAFPHost = host
                smbAFPPort = String(port)
            case .etherTalk(let iface, let addr):
                smbAFPTransport = 1
                smbAFPHost = "\(addr.network).\(addr.node).\(addr.socket)"
                smbInterface = iface
            case .udp(let bindAddr, let bindPort, _):
                smbAFPTransport = 0
                smbAFPHost = bindAddr
                smbAFPPort = String(bindPort)
            }
            smbGuest = isGuest
            smbUsername = username
            smbPassword = password
        } else {
            guard !davRunning && !davStarting else { return }
            switch selection.transport {
            case .tcp(let host, let port):
                davAFPTransport = 0
                davAFPHost = host
                davAFPPort = String(port)
            case .etherTalk(let iface, let addr):
                davAFPTransport = 1
                davAFPHost = "\(addr.network).\(addr.node).\(addr.socket)"
                davInterface = iface
            case .udp(let bindAddr, let bindPort, _):
                davAFPTransport = 0
                davAFPHost = bindAddr
                davAFPPort = String(bindPort)
            }
        }
        persistConfig()
    }

    // MARK: - SMB Lifecycle

    var smbConnectURL: String {
        guard smbRunning, smbBoundPort > 0 else { return "" }
        let host = smbBindHost == "0.0.0.0" ? "127.0.0.1" : smbBindHost
        return "smb://\(host):\(smbBoundPort)/"
    }

    func startSMB(availableInterfaces: [String], useXPC: Bool, localNode: UInt8) {
        guard !smbRunning, !smbStarting else { return }
        smbError = ""

        let requestedPort = UInt16(smbPort.trimmingCharacters(in: .whitespaces)) ?? 0
        let bindHost = smbBindHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : smbBindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverName = smbServerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "AfterTalk" : smbServerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let useTestMode = smbTestMode
        let transportMode = smbAFPTransport
        let host = smbAFPHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let afpPort = UInt16(smbAFPPort.trimmingCharacters(in: .whitespaces)) ?? 548
        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let resolvedIface: String? = {
            if !smbInterface.isEmpty && validInterfaces.contains(smbInterface) {
                return smbInterface
            }
            return validInterfaces.first
        }()
        let isGuest = smbGuest
        let user = smbUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = smbPassword
        let readOnly = smbReadOnly

        if !useTestMode && host.isEmpty {
            smbError = "Select or enter an AFP server address."
            return
        }

        persistConfig()
        smbStarting = true
        smbStatus = "Starting SMB proxy..."

        smbTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let backend: SMBBackend
                if useTestMode {
                    backend = MemoryBackend()
                } else {
                    let client = try Self.makeAFPClient(
                        isEtherTalk: transportMode == 1,
                        host: host,
                        port: afpPort,
                        interface: resolvedIface,
                        useXPC: useXPC,
                        localNode: localNode
                    )
                    let afpBackend = AFPBackend(client: client, readOnly: readOnly)
                    if isGuest || user.isEmpty {
                        try await afpBackend.connect(username: nil, password: nil)
                    } else {
                        try await afpBackend.connect(username: user, password: pass)
                    }
                    try Task.checkCancellation()
                    backend = afpBackend
                }

                let server = SMBServer(port: requestedPort, serverName: serverName, host: bindHost)
                await server.setBackend(backend)
                let actualPort = try await server.start()

                self.smbServer = server
                self.smbBoundPort = actualPort
                self.smbStarting = false
                self.smbRunning = true
                self.smbStatus = "Listening on \(bindHost):\(actualPort)"

                try await server.wait()
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.smbError = PlatinumForm.friendlyError(error)
            }

            self.smbServer = nil
            self.smbBoundPort = 0
            self.smbStarting = false
            self.smbRunning = false
            self.smbStatus = self.smbError.isEmpty ? "Stopped" : "Stopped"
        }
    }

    func stopSMB() {
        smbTask?.cancel()
        smbTask = nil
        guard let server = smbServer else {
            smbStarting = false
            smbRunning = false
            smbStatus = "Stopped"
            return
        }
        smbStatus = "Stopping..."
        Task { try? await server.stop() }
    }

    // MARK: - WebDAV Lifecycle

    var webdavConnectURL: String {
        guard davRunning else { return "" }
        let host = davBindHost == "0.0.0.0" ? "127.0.0.1" : davBindHost
        let port = UInt16(davPort.trimmingCharacters(in: .whitespaces)) ?? 8080
        return "http://\(host):\(port)/"
    }

    func startWebDAV(availableInterfaces: [String], useXPC: Bool, localNode: UInt8) {
        guard !davRunning, !davStarting else { return }
        davError = ""

        let host = davAFPHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            davError = "Select or enter an AFP server address."
            return
        }

        let afpPort = UInt16(davAFPPort.trimmingCharacters(in: .whitespaces)) ?? 548
        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let resolvedIface: String? = {
            if !davInterface.isEmpty && validInterfaces.contains(davInterface) {
                return davInterface
            }
            return validInterfaces.first
        }()
        let bindHost = davBindHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : davBindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let listenPort = UInt16(davPort.trimmingCharacters(in: .whitespaces)) ?? 8080
        let transportMode = davAFPTransport
        let readOnly = davReadOnly

        persistConfig()
        davStarting = true
        davStatus = "Starting WebDAV proxy..."

        webdavTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let client = try Self.makeAFPClient(
                    isEtherTalk: transportMode == 1,
                    host: host,
                    port: afpPort,
                    interface: resolvedIface,
                    useXPC: useXPC,
                    localNode: localNode
                )
                try Task.checkCancellation()
                let backend = AFPWebDAVBackend(client: client, readOnly: readOnly)
                var config = WebDAVServerConfig()
                config.host = bindHost
                config.port = listenPort

                let server = WebDAVServer(config: config)
                await server.setBackend(backend)
                try await server.start()

                self.webdavServer = server
                self.davStarting = false
                self.davRunning = true
                self.davStatus = "Listening on http://\(bindHost):\(listenPort)/"
            } catch is CancellationError {
                self.davStarting = false
                self.davRunning = false
                self.davStatus = "Stopped"
            } catch {
                self.davStarting = false
                self.davRunning = false
                self.davError = PlatinumForm.friendlyError(error)
                self.davStatus = "Stopped"
            }
        }
    }

    func stopWebDAV() {
        webdavTask?.cancel()
        webdavTask = nil
        guard let server = webdavServer else {
            davStarting = false
            davRunning = false
            davStatus = "Stopped"
            return
        }
        davStatus = "Stopping..."
        webdavServer = nil
        Task { @MainActor [weak self] in
            try? await server.stop()
            self?.davRunning = false
            self?.davStarting = false
            self?.davStatus = "Stopped"
        }
    }

    func stopAll() {
        stopSMB()
        stopWebDAV()
    }

    func copyToClipboard(_ text: String) {
        PlatformBridge.copyToClipboard(text)
    }

    // MARK: - Transport Factory

    private static func makeAFPClient(
        isEtherTalk: Bool,
        host: String,
        port: UInt16,
        interface: String?,
        useXPC: Bool,
        localNode: UInt8
    ) throws -> AFPClient {
        if isEtherTalk {
            guard let iface = interface, !iface.isEmpty, iface != "(none)" else {
                throw NSError(domain: "AfterTalkProxy", code: 1, userInfo: [NSLocalizedDescriptionKey: "Select a valid network interface."])
            }
            let addr = try parseAppleTalkAddress(host)
            let transport = AppleTalkTransport(
                interface: iface,
                serverSLS: addr,
                localNode: localNode,
                ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                    #if os(macOS)
                    if useXPC { return XPCDDPDatagramIO() }
                    #endif
                    return LocalAppleTalkService()
                }
            )
            return AFPClient(transport: transport)
        } else {
            #if os(macOS)
            let transport: AFPTransport = useXPC
                ? DSITransport(frameTransport: XPCDSIFrameTransport(host: host, port: port))
                : DSITransport(host: host, port: port)
            #else
            let transport: AFPTransport = DSITransport(host: host, port: port)
            #endif
            return AFPClient(transport: transport)
        }
    }

    static func parseAppleTalkAddress(_ input: String) throws -> AppleTalkAddress {
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count == 3,
              let net = UInt16(parts[0]),
              let node = UInt8(parts[1]),
              let sock = UInt8(parts[2]) else {
            throw NSError(
                domain: "AfterTalkProxy",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Enter a valid AppleTalk address (for example, 65280.128.250)."]
            )
        }
        return AppleTalkAddress(network: net, node: node, socket: sock)
    }
}
