// AfterTalkHelper.swift
// AfterTalkHelper
//
// Privileged XPC service that handles AFP/DSI (TCP) and EtherTalk/UDP operations.
// Enforces peer code-signing verification, least-privilege protocol export, and strict input validation.

import Foundation
import Security
import AFPProtocol
import AppleTalkCore
import Shared
import os.log
import Logging

// MARK: - Broadcast Log Handler

/// A swift-log handler that outputs to OSLog AND broadcasts to XPC subscribers
public struct BroadcastLogHandler: Logging.LogHandler {
    private let osLog: OSLog
    private let label: String
    public var logLevel: Logging.Logger.Level
    public var metadata: Logging.Logger.Metadata = [:]

    public init(label: String, level: Logging.Logger.Level = .info) {
        self.label = label
        self.osLog = OSLog(subsystem: label, category: "default")
        self.logLevel = level
    }

    public subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    public func log(
        level: Logging.Logger.Level,
        message: Logging.Logger.Message,
        metadata: Logging.Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        let messageString = "\(message)"

        let osLogType: OSLogType
        switch level {
        case .trace, .debug:
            osLogType = .debug
        case .info, .notice:
            osLogType = .default
        case .warning, .error:
            osLogType = .error
        case .critical:
            osLogType = .fault
        }
        let fullMessage = "[\(level)] \(messageString)"
        os_log("%{public}@", log: osLog, type: osLogType, fullMessage)

        let levelString: String
        switch level {
        case .trace, .debug: levelString = "debug"
        case .info, .notice: levelString = "info"
        case .warning, .error: levelString = "error"
        case .critical: levelString = "fault"
        }

        let category = source.components(separatedBy: ".").last ?? "default"
        let msg = XPCLogMessage(level: levelString, category: category, message: messageString)
        LogStore.shared.log(msg)
    }
}

/// Configure logging to broadcast to XPC subscribers
public func configureBroadcastLogging(level: Logging.Logger.Level = .info) {
    LoggingSystem.bootstrap { label in
        BroadcastLogHandler(label: label, level: level)
    }
}

// MARK: - Global Log Store

/// Shared log store for all connections - keeps history and broadcasts to subscribers
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()

    private let lock = NSLock()
    private var logs: [XPCLogMessage] = []
    private var subscribers: [ObjectIdentifier: NSXPCConnection] = [:]
    private(set) var connectionCount: Int = 0
    private var activeConnections: [String: ConnectionHandler] = [:]

    private init() {}

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func log(_ message: XPCLogMessage) {
        let currentSubscribers = withLock {
            logs.append(message)
            if logs.count > 1000 {
                logs.removeFirst(logs.count - 1000)
            }
            return subscribers
        }

        for (_, connection) in currentSubscribers {
            if let client = connection.remoteObjectProxy as? AfterTalkHelperClientProtocol {
                client.didReceiveLogMessage?(message)
            }
        }
    }

    func getAllLogs() -> [XPCLogMessage] {
        withLock { logs }
    }

    func subscribe(_ connection: NSXPCConnection) {
        withLock { subscribers[ObjectIdentifier(connection)] = connection }
    }

    func unsubscribe(_ connection: NSXPCConnection) {
        _ = withLock { subscribers.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    func incrementConnectionCount() {
        withLock { connectionCount += 1 }
    }

    func decrementConnectionCount() {
        withLock { connectionCount = max(0, connectionCount - 1) }
    }

    func clear() {
        withLock { logs.removeAll() }
    }

    // MARK: - Connection Registry

    func registerConnection(_ handler: ConnectionHandler, id: String) {
        withLock { activeConnections[id] = handler }
    }

    func unregisterConnection(id: String) {
        _ = withLock { activeConnections.removeValue(forKey: id) }
    }

    func getActiveConnectionInfos() -> [XPCConnectionInfo] {
        let handlers = withLock { Array(activeConnections.values) }
        return handlers.compactMap { $0.getConnectionInfoSnapshot() }
    }

    func broadcastConnectionUpdate() {
        let infos = getActiveConnectionInfos()
        let currentSubscribers = withLock { subscribers }

        for (_, connection) in currentSubscribers {
            if let client = connection.remoteObjectProxy as? AfterTalkHelperClientProtocol {
                client.didReceiveConnectionUpdate?(infos)
            }
        }
    }
}

// MARK: - Peer Authorization

private enum PeerRole {
    case transportOnly  // FSKit extension (least privilege)
    case fullClient     // Main AfterTalk app or signed CLI
}

private enum PeerVerifier {
    private static let allowedBundleIdentifiers: Set<String> = [
        "com.codebutler.aftertalk",
        "com.codebutler.aftertalk.AfterTalkFS",
        "com.codebutler.aftertalk.fs",
        "com.codebutler.aftertalk.cli",
        "aft"
    ]

    private static let selfTeamIdentifier: String? = {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let code = selfCode else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return nil
        }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    /// Verify peer identity via macOS Security framework and determine least-privilege role.
    static func verifyAndConfigure(_ connection: NSXPCConnection, logger: Logging.Logger) -> PeerRole? {
        // When helper has a valid Apple Team Identifier, enforce kernel-level XPC code signing requirement
        if let teamID = selfTeamIdentifier, !teamID.isEmpty {
            let requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
            connection.setCodeSigningRequirement(requirement)
        }

        // Inspect peer signing info via PID to check allowed bundle identifier and determine role
        let pid = connection.processIdentifier
        let attrs: [String: Any] = [kSecGuestAttributePid as String: pid]
        var guestCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &guestCode) == errSecSuccess,
              let code = guestCode else {
            logger.warning("Rejected XPC connection from pid \(pid): unable to inspect SecCode")
            return nil
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let sCode = staticCode else {
            logger.warning("Rejected XPC connection from pid \(pid): unable to copy static code")
            return nil
        }

        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            logger.warning("Rejected XPC connection from pid \(pid): unable to read signing info")
            return nil
        }

        let peerTeam = info[kSecCodeInfoTeamIdentifier as String] as? String
        let peerID = info[kSecCodeInfoIdentifier as String] as? String ?? ""

        // If we are team-signed, peer must carry the exact same Team ID
        if let selfTeam = selfTeamIdentifier, !selfTeam.isEmpty {
            guard peerTeam == selfTeam else {
                logger.warning("Rejected XPC connection from pid \(pid) (\(peerID)): team mismatch")
                return nil
            }
        } else {
            // Ad-hoc / unsigned local dev build: require valid identifier AND same UID (or root/fskitd)
            let peerUID = connection.effectiveUserIdentifier
            let myUID = geteuid()
            guard peerUID == myUID || peerUID == 0 || myUID == 0 else {
                logger.warning("Rejected XPC connection from pid \(pid): UID mismatch")
                return nil
            }
        }

        let isAllowedID = allowedBundleIdentifiers.contains(peerID) ||
            peerID.hasPrefix("com.codebutler.aftertalk")
        guard isAllowedID else {
            logger.warning("Rejected XPC connection from unauthorized identifier '\(peerID)' (pid \(pid))")
            return nil
        }

        // Least-privilege split: FSKit extension only receives transport methods, not monitor/log subscription
        if peerID.hasSuffix(".AfterTalkFS") || peerID.hasSuffix(".fs") {
            return .transportOnly
        }
        return .fullClient
    }
}

// MARK: - Input Validation Helpers

private enum XPCInputValidator {
    private static let maxLogMessageLength = 4096
    private static let maxLogCategoryLength = 64
    private static let validLogLevels: Set<String> = ["trace", "debug", "info", "notice", "warning", "error", "fault", "critical"]

    static func validateInterfaceSpec(_ spec: String) throws {
        guard !spec.isEmpty, spec.count <= 64 else {
            throw XPCValidationError.invalidInterface(spec)
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.,:-"))
        guard spec.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw XPCValidationError.invalidInterface(spec)
        }
        // Validate primary interface name exists on the host (supports optional ",recvIface" syntax)
        let parts = spec.split(separator: ",", maxSplits: 1).map(String.init)
        let primary = parts[0]
        if primary != "pktap" && !primary.isEmpty {
            guard if_nametoindex(primary) != 0 else {
                throw XPCValidationError.invalidInterface(primary)
            }
        }
    }

    static func validateUDPPort(_ port: UInt16) throws {
        // Prevent unprivileged callers from asking root daemon to bind privileged ports (< 1024)
        guard port >= 1024 else {
            throw XPCValidationError.privilegedPortForbidden(port)
        }
    }

    static func clampTimeout(_ timeout: Double) -> Double {
        guard timeout.isFinite else { return 3.0 }
        return min(max(timeout, 0.5), 30.0)
    }

    static func sanitizeLog(level: String, category: String, message: String) -> XPCLogMessage {
        let lowerLevel = level.lowercased()
        let safeLevel = validLogLevels.contains(lowerLevel) ? lowerLevel : "info"
        let safeCategory = String(category.prefix(maxLogCategoryLength))
        let safeMessage = String(message.prefix(maxLogMessageLength))
        return XPCLogMessage(level: safeLevel, category: safeCategory, message: safeMessage)
    }
}

private enum XPCValidationError: LocalizedError {
    case invalidInterface(String)
    case privilegedPortForbidden(UInt16)

    var errorDescription: String? {
        switch self {
        case .invalidInterface(let name):
            return "Invalid or unknown network interface: \(name)"
        case .privilegedPortForbidden(let port):
            return "Binding privileged UDP port \(port) is not permitted (must be >= 1024)"
        }
    }
}

// MARK: - XPC Listener Delegate

/// Main XPC service class that creates per-connection handlers
final class AfterTalkHelper: NSObject, NSXPCListenerDelegate {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.service")

    nonisolated func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard let role = PeerVerifier.verifyAndConfigure(newConnection, logger: logger) else {
            return false
        }

        let connectionID = UUID().uuidString
        let handler = ConnectionHandler(connectionID: connectionID, xpcConnection: newConnection)

        // Export least-privilege interface based on verified peer role
        let interface: NSXPCInterface
        switch role {
        case .transportOnly:
            interface = NSXPCInterface(with: AfterTalkTransportProtocol.self)
            interface.setClasses(
                NSSet(array: [XPCNetworkTransport.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkTransportProtocol.connect(transport:serverNet:serverNode:serverSocket:reply:)),
                argumentIndex: 0,
                ofReply: false
            )
            newConnection.remoteObjectInterface = NSXPCInterface(with: AfterTalkTransportClientProtocol.self)

        case .fullClient:
            interface = NSXPCInterface(with: AfterTalkHelperProtocol.self)
            interface.setClasses(
                NSSet(array: [NSArray.self, XPCLogMessage.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperProtocol.subscribeToLogs(reply:)),
                argumentIndex: 0,
                ofReply: true
            )
            interface.setClasses(
                NSSet(array: [NSArray.self, XPCConnectionInfo.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperProtocol.getActiveConnections(reply:)),
                argumentIndex: 0,
                ofReply: true
            )
            interface.setClasses(
                NSSet(array: [XPCNetworkTransport.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperProtocol.connect(transport:serverNet:serverNode:serverSocket:reply:)),
                argumentIndex: 0,
                ofReply: false
            )
            interface.setClasses(
                NSSet(array: [XPCNetworkTransport.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperProtocol.discoverServers(transport:timeout:reply:)),
                argumentIndex: 0,
                ofReply: false
            )
            interface.setClasses(
                NSSet(array: [NSArray.self, XPCServerInfo.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperProtocol.discoverServers(transport:timeout:reply:)),
                argumentIndex: 0,
                ofReply: true
            )
            interface.setClasses(
                NSSet(array: [XPCNetworkTransport.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperProtocol.subscribeToServerDiscovery(transport:reply:)),
                argumentIndex: 0,
                ofReply: false
            )
            interface.setClasses(
                NSSet(array: [NSArray.self, XPCServerInfo.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperProtocol.subscribeToServerDiscovery(transport:reply:)),
                argumentIndex: 0,
                ofReply: true
            )

            let clientInterface = NSXPCInterface(with: AfterTalkHelperClientProtocol.self)
            clientInterface.setClasses(
                NSSet(array: [XPCLogMessage.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperClientProtocol.didReceiveLogMessage(_:)),
                argumentIndex: 0,
                ofReply: false
            )
            clientInterface.setClasses(
                NSSet(array: [NSArray.self, XPCConnectionInfo.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkHelperClientProtocol.didReceiveConnectionUpdate(_:)),
                argumentIndex: 0,
                ofReply: false
            )
            clientInterface.setClasses(
                NSSet(array: [NSArray.self, XPCServerInfo.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkMonitorClientProtocol.didReceiveServerUpdate(_:)),
                argumentIndex: 0,
                ofReply: false
            )
            newConnection.remoteObjectInterface = clientInterface
        }

        newConnection.exportedInterface = interface
        newConnection.exportedObject = handler

        newConnection.invalidationHandler = { [weak handler, weak self] in
            handler?.handleConnectionInvalidated()
            LogStore.shared.unsubscribe(newConnection)
            LogStore.shared.decrementConnectionCount()
            self?.logger.info("XPC disconnected: \(connectionID)")
        }

        // ConnectionHandler already has xpcConnection and connectionID set BEFORE resume()
        newConnection.resume()

        LogStore.shared.incrementConnectionCount()
        logger.info("XPC connected: \(connectionID) (role: \(role))")
        return true
    }
}

// MARK: - Actor-Isolated Connection State

private actor ConnectionState {
    enum ActiveTransport {
        case none
        case tcp(DSISession)
        case appleTalk(AppleTalkTransport)
    }

    var activeTransport: ActiveTransport = .none
    var transportType: String = ""
    var serverAddress: String = ""
    var connectedAt: Date?
    var isSessionOpen: Bool = false
    var username: String = ""

    func currentTransport() throws -> any AFPTransport {
        switch activeTransport {
        case .tcp(let session):
            return session
        case .appleTalk(let transport):
            return transport
        case .none:
            throw XPCTransportError.notConnected
        }
    }

    func disconnectExisting() async {
        let existing = activeTransport
        activeTransport = .none
        transportType = ""
        serverAddress = ""
        connectedAt = nil
        isSessionOpen = false
        username = ""

        switch existing {
        case .tcp(let session):
            await session.disconnect()
        case .appleTalk(let transport):
            await transport.disconnect()
        case .none:
            break
        }
    }

    func setConnected(transport: ActiveTransport, type: String, address: String) -> XPCConnectionInfo {
        let now = Date()
        self.activeTransport = transport
        self.transportType = type
        self.serverAddress = address
        self.connectedAt = now
        self.isSessionOpen = false
        return XPCConnectionInfo(
            connectionID: "",
            transportType: type,
            serverAddress: address,
            username: username,
            connectedAt: now,
            isSessionOpen: false
        )
    }

    func setSessionOpen(_ open: Bool) {
        self.isSessionOpen = open
    }

    func setUsername(_ name: String) {
        self.username = name
    }

    func snapshot(connectionID: String) -> XPCConnectionInfo? {
        guard let connectedAt = connectedAt, !transportType.isEmpty else {
            return nil
        }
        return XPCConnectionInfo(
            connectionID: connectionID,
            transportType: transportType,
            serverAddress: serverAddress,
            username: username,
            connectedAt: connectedAt,
            isSessionOpen: isSessionOpen
        )
    }
}

private enum XPCTransportError: LocalizedError {
    case notConnected

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected"
        }
    }
}

// MARK: - Per-Connection Handler

/// Handles XPC requests for a single connection with actor-isolated transport state
final class ConnectionHandler: NSObject, AfterTalkHelperProtocol, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.handler")

    private let state = ConnectionState()
    private let snapshotLock = NSLock()
    private var cachedInfo: XPCConnectionInfo?

    let connectionID: String
    weak var xpcConnection: NSXPCConnection?

    init(connectionID: String, xpcConnection: NSXPCConnection) {
        self.connectionID = connectionID
        self.xpcConnection = xpcConnection
        super.init()
    }

    private func updateCachedSnapshot(_ info: XPCConnectionInfo?) {
        snapshotLock.lock()
        cachedInfo = info
        snapshotLock.unlock()
    }

    func getConnectionInfoSnapshot() -> XPCConnectionInfo? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return cachedInfo
    }

    // MARK: - Connection Lifecycle

    func handleConnectionInvalidated() {
        logger.info("XPC connection invalidated: \(connectionID)")

        updateCachedSnapshot(nil)
        LogStore.shared.unregisterConnection(id: connectionID)
        LogStore.shared.broadcastConnectionUpdate()

        // Disconnect active transport inside actor (captures existing transport BEFORE clearing)
        Task {
            await self.state.disconnectExisting()
        }
    }

    // MARK: - AFP Transport Operations

    nonisolated func getServerStatus(reply: @escaping @Sendable (Data?, String?) -> Void) {
        Task {
            do {
                let transport = try await self.state.currentTransport()
                let data = try await transport.getServerStatus()
                reply(data, nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    nonisolated func openSession(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task {
            do {
                let transport = try await self.state.currentTransport()
                try await transport.openSession()
                await self.state.setSessionOpen(true)
                let snap = await self.state.snapshot(connectionID: self.connectionID)
                self.updateCachedSnapshot(snap)
                LogStore.shared.broadcastConnectionUpdate()
                reply(true, nil)
            } catch {
                reply(false, error.localizedDescription)
            }
        }
    }

    nonisolated func sendAFPCommand(_ commandData: Data, reply: @escaping @Sendable (Data?, Int32, String?) -> Void) {
        Task {
            do {
                let transport = try await self.state.currentTransport()
                let data = try await transport.sendAFPCommand(commandData)
                reply(data, 0, nil)
            } catch AFPError.afpError(let code, let payload) {
                reply(payload.isEmpty ? nil : payload, code, nil)
            } catch {
                reply(nil, 0, error.localizedDescription)
            }
        }
    }

    nonisolated func sendAFPWrite(_ commandData: Data, writeData: Data, reply: @escaping @Sendable (Data?, Int32, String?) -> Void) {
        Task {
            do {
                let transport = try await self.state.currentTransport()
                let data = try await transport.sendAFPWrite(commandData, writeData: writeData)
                reply(data, 0, nil)
            } catch AFPError.afpError(let code, let payload) {
                reply(payload.isEmpty ? nil : payload, code, nil)
            } catch {
                reply(nil, 0, error.localizedDescription)
            }
        }
    }

    // MARK: - Logging

    nonisolated func sendLog(level: String, category: String, message: String) {
        let msg = XPCInputValidator.sanitizeLog(level: level, category: category, message: message)
        LogStore.shared.log(msg)
    }

    // MARK: - Monitoring

    nonisolated func subscribeToLogs(reply: @escaping @Sendable ([XPCLogMessage]) -> Void) {
        guard let connection = xpcConnection else {
            reply([])
            return
        }
        LogStore.shared.subscribe(connection)
        reply(LogStore.shared.getAllLogs())
    }

    nonisolated func unsubscribeFromLogs(reply: @escaping @Sendable () -> Void) {
        if let connection = xpcConnection {
            LogStore.shared.unsubscribe(connection)
        }
        reply()
    }

    nonisolated func getConnectionCount(reply: @escaping @Sendable (Int) -> Void) {
        reply(LogStore.shared.connectionCount)
    }

    nonisolated func getActiveConnections(reply: @escaping @Sendable ([XPCConnectionInfo]) -> Void) {
        reply(LogStore.shared.getActiveConnectionInfos())
    }

    nonisolated func setConnectionInfo(username: String, reply: @escaping @Sendable () -> Void) {
        let safeName = String(username.prefix(128))
        Task {
            await self.state.setUsername(safeName)
            let snap = await self.state.snapshot(connectionID: self.connectionID)
            self.updateCachedSnapshot(snap)
            LogStore.shared.broadcastConnectionUpdate()
            reply()
        }
    }

    // MARK: - Transport-Generic Methods (Unified API)

    nonisolated func connect(
        transport: XPCNetworkTransport,
        serverNet: UInt16,
        serverNode: UInt8,
        serverSocket: UInt8,
        reply: @escaping @Sendable (Bool, String?) -> Void
    ) {
        logger.info("connect: transport=\(transport.description) server=\(serverNet).\(serverNode).\(serverSocket)")
        let networkTransport = transport.transport

        Task {
            do {
                // Cleanly disconnect any prior transport before replacing it
                await self.state.disconnectExisting()

                switch networkTransport {
                case .tcp(let host, let port):
                    let session = DSISession(host: host, port: port)
                    try await session.connect()
                    _ = await self.state.setConnected(transport: .tcp(session), type: "tcp", address: "\(host):\(port)")

                case .etherTalk(let interface):
                    try XPCInputValidator.validateInterfaceSpec(interface)
                    let serverSLS = AppleTalkAddress(network: serverNet, node: serverNode, socket: serverSocket)
                    let atTransport = AppleTalkTransport(
                        interface: interface,
                        serverSLS: serverSLS,
                        sourceSocket: 244,
                        localNode: 1,
                        ioFactory: { LocalAppleTalkService() }
                    )
                    try await atTransport.connect()
                    _ = await self.state.setConnected(
                        transport: .appleTalk(atTransport),
                        type: "ethertalk",
                        address: "\(serverNet).\(serverNode).\(serverSocket)"
                    )

                case .udp(let bindAddress, let port):
                    try XPCInputValidator.validateUDPPort(port)
                    let bindSpec = "\(bindAddress):\(port)"
                    let serverSLS = AppleTalkAddress(network: serverNet, node: serverNode, socket: serverSocket)
                    let atTransport = AppleTalkTransport(
                        interface: bindSpec,
                        serverSLS: serverSLS,
                        sourceSocket: 244,
                        localNode: 0xC8,
                        ioFactory: { AppleTalkUDPTunnelService(defaultPort: port) }
                    )
                    try await atTransport.connect()
                    _ = await self.state.setConnected(
                        transport: .appleTalk(atTransport),
                        type: "udp",
                        address: "\(serverNet).\(serverNode).\(serverSocket)"
                    )
                }

                let snap = await self.state.snapshot(connectionID: self.connectionID)
                self.updateCachedSnapshot(snap)
                LogStore.shared.registerConnection(self, id: self.connectionID)
                LogStore.shared.broadcastConnectionUpdate()
                reply(true, nil)
            } catch {
                self.logger.error("connect failed: \(error.localizedDescription)")
                self.updateCachedSnapshot(nil)
                LogStore.shared.unregisterConnection(id: self.connectionID)
                LogStore.shared.broadcastConnectionUpdate()
                reply(false, error.localizedDescription)
            }
        }
    }

    nonisolated func disconnect(reply: @escaping @Sendable () -> Void) {
        logger.info("disconnect: \(connectionID)")
        Task {
            await self.state.disconnectExisting()
            self.updateCachedSnapshot(nil)
            LogStore.shared.unregisterConnection(id: self.connectionID)
            LogStore.shared.broadcastConnectionUpdate()
            reply()
        }
    }

    nonisolated func discoverServers(
        transport: XPCNetworkTransport,
        timeout: Double,
        reply: @escaping @Sendable ([XPCServerInfo], String?) -> Void
    ) {
        let clampedTimeout = XPCInputValidator.clampTimeout(timeout)
        logger.info("discoverServers: transport=\(transport.description) timeout=\(clampedTimeout)")
        let networkTransport = transport.transport

        Task {
            do {
                let interface: String
                let io: AppleTalkDatagramIO

                switch networkTransport {
                case .tcp:
                    reply([], "TCP transport does not support NBP discovery")
                    return
                case .etherTalk(let iface):
                    try XPCInputValidator.validateInterfaceSpec(iface)
                    interface = iface
                    io = LocalAppleTalkService()
                case .udp(let bindAddress, let port):
                    try XPCInputValidator.validateUDPPort(port)
                    interface = "\(bindAddress):\(port)"
                    io = AppleTalkUDPTunnelService(defaultPort: port)
                }

                try await io.open(interface: interface, promiscuous: true)
                do {
                    let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
                    try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

                    let nbpRequest = NBPBuilder.lookupPacket(
                        object: "=",
                        type: "AFPServer",
                        zone: "*",
                        id: UInt8.random(in: 1...255),
                        address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
                    )

                    var tuples: [NBPTuple] = []
                    var seen: Set<String> = []
                    let deadline = Date().addingTimeInterval(clampedTimeout)
                    var lastLookup = Date.distantPast

                    while Date() < deadline && !Task.isCancelled {
                        if Date().timeIntervalSince(lastLookup) >= 2.0 {
                            try await io.sendDDP(
                                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                                sourceSocket: 0x20,
                                protocolType: DDPConstants.protocolNBP,
                                payload: nbpRequest
                            )
                            try await io.sendDDP(
                                destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                                sourceSocket: 0x20,
                                protocolType: DDPConstants.protocolNBP,
                                payload: nbpRequest
                            )
                            lastLookup = Date()
                        }

                        if let datagram = try await io.readDDP() {
                            guard datagram.protocolType == DDPConstants.protocolNBP else { continue }
                            let replyTuples = NBPParser.parseLookupReply(datagram.payload)
                            for tuple in replyTuples {
                                let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                                if seen.insert(key).inserted {
                                    tuples.append(tuple)
                                }
                            }
                        } else {
                            // Pace polling to avoid busy-spinning CPU when no packets are queued
                            try await Task.sleep(nanoseconds: 5_000_000)
                        }
                    }

                    await io.close()

                    let servers = tuples.map { tuple in
                        XPCServerInfo(
                            name: tuple.object,
                            type: tuple.type,
                            nbpZone: tuple.zone,
                            network: tuple.network,
                            node: tuple.node,
                            socket: tuple.socket,
                            tcpAddresses: []
                        )
                    }
                    reply(servers, nil)
                } catch {
                    await io.close()
                    throw error
                }
            } catch {
                self.logger.error("discoverServers failed: \(error.localizedDescription)")
                reply([], error.localizedDescription)
            }
        }
    }

    nonisolated func subscribeToServerDiscovery(
        transport: XPCNetworkTransport,
        reply: @escaping @Sendable ([XPCServerInfo]) -> Void
    ) {
        logger.info("subscribeToServerDiscovery: not yet implemented")
        reply([])
    }

    nonisolated func unsubscribeFromServerDiscovery(reply: @escaping @Sendable () -> Void) {
        logger.info("unsubscribeFromServerDiscovery")
        reply()
    }
}
