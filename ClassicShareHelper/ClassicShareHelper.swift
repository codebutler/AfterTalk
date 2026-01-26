// ClassicShareHelper.swift
// ClassicShareHelper
//
// XPC service that handles AFP/DSI (TCP) operations
// Both the main UI app and FSKit extension connect to this service

import Foundation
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

    public init(label: String, level: Logging.Logger.Level = .debug) {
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

        // Map swift-log levels to os_log types
        // Using .default for info so it shows in log stream without --level flags
        // To see debug logs, use: log stream --level debug --predicate 'subsystem == "..."'
        let osLogType: OSLogType
        switch level {
        case .trace, .debug:
            osLogType = .debug
        case .info, .notice:
            osLogType = .default  // .default is always visible, .info is filtered
        case .warning, .error:
            osLogType = .error
        case .critical:
            osLogType = .fault
        }
        let fullMessage = "[\(level)] \(messageString)"
        os_log("%{public}@", log: osLog, type: osLogType, fullMessage)

        // Broadcast to XPC subscribers
        let levelString: String
        switch level {
        case .trace, .debug: levelString = "debug"
        case .info, .notice: levelString = "info"
        case .warning, .error: levelString = "error"
        case .critical: levelString = "fault"
        }

        // Extract category from source or use label
        let category = source.components(separatedBy: ".").last ?? "default"
        let msg = XPCLogMessage(level: levelString, category: category, message: messageString)
        LogStore.shared.log(msg)
    }
}

/// Configure logging to broadcast to XPC subscribers
public func configureBroadcastLogging(level: Logging.Logger.Level = .debug) {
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

    /// Add a log entry and broadcast to all subscribers
    func log(_ message: XPCLogMessage) {
        lock.lock()
        logs.append(message)
        // Keep last 1000 entries
        if logs.count > 1000 {
            logs.removeFirst(logs.count - 1000)
        }
        let currentSubscribers = subscribers
        lock.unlock()

        // Broadcast to subscribers
        for (_, connection) in currentSubscribers {
            if let client = connection.remoteObjectProxy as? ClassicShareHelperClientProtocol {
                client.didReceiveLogMessage?(message)
            }
        }
    }

    /// Get all existing logs
    func getAllLogs() -> [XPCLogMessage] {
        lock.lock()
        defer { lock.unlock() }
        return logs
    }

    /// Subscribe a connection to receive log updates
    func subscribe(_ connection: NSXPCConnection) {
        lock.lock()
        subscribers[ObjectIdentifier(connection)] = connection
        lock.unlock()
    }

    /// Unsubscribe a connection
    func unsubscribe(_ connection: NSXPCConnection) {
        lock.lock()
        subscribers.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    /// Track connection count
    func incrementConnectionCount() {
        lock.lock()
        connectionCount += 1
        lock.unlock()
    }

    func decrementConnectionCount() {
        lock.lock()
        connectionCount = max(0, connectionCount - 1)
        lock.unlock()
    }

    /// Clear all logs
    func clear() {
        lock.lock()
        logs.removeAll()
        lock.unlock()
    }

    // MARK: - Connection Registry

    /// Register a connection handler for tracking
    func registerConnection(_ handler: ConnectionHandler, id: String) {
        lock.lock()
        activeConnections[id] = handler
        lock.unlock()
    }

    /// Unregister a connection handler
    func unregisterConnection(id: String) {
        lock.lock()
        activeConnections.removeValue(forKey: id)
        lock.unlock()
    }

    /// Get info for all active connections
    func getActiveConnectionInfos() -> [XPCConnectionInfo] {
        lock.lock()
        let handlers = activeConnections.values
        lock.unlock()

        return handlers.compactMap { $0.getConnectionInfo() }
    }

    /// Broadcast connection update to all subscribers
    func broadcastConnectionUpdate() {
        let infos = getActiveConnectionInfos()

        lock.lock()
        let currentSubscribers = subscribers
        lock.unlock()

        for (_, connection) in currentSubscribers {
            if let client = connection.remoteObjectProxy as? ClassicShareHelperClientProtocol {
                client.didReceiveConnectionUpdate?(infos)
            }
        }
    }
}

// MARK: - XPC Listener Delegate

/// Main XPC service class that creates per-connection handlers
final class ClassicShareHelper: NSObject, NSXPCListenerDelegate {
    private let logger = Logger(label: "com.retromount.app.helper.service")

    nonisolated func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        logger.info("Helper v\(helperVersion) accepting new XPC connection")

        // Create a per-connection handler
        let handler = ConnectionHandler()
        let connectionID = String(format: "%08X", ObjectIdentifier(handler).hashValue & 0xFFFFFFFF)

        // Configure the connection with both protocols (AFP and EtherTalk)
        // We use ClassicShareHelperProtocol which includes all methods
        let interface = NSXPCInterface(with: ClassicShareHelperProtocol.self)
        // Register XPCLogMessage for subscribeToLogs return value
        interface.setClasses(
            NSSet(array: [NSArray.self, XPCLogMessage.self]) as! Set<AnyHashable>,
            for: #selector(ClassicShareHelperProtocol.subscribeToLogs(reply:)),
            argumentIndex: 0,
            ofReply: true
        )
        // Register XPCConnectionInfo for getActiveConnections return value
        interface.setClasses(
            NSSet(array: [NSArray.self, XPCConnectionInfo.self]) as! Set<AnyHashable>,
            for: #selector(ClassicShareHelperProtocol.getActiveConnections(reply:)),
            argumentIndex: 0,
            ofReply: true
        )
        // Register XPCServerInfo for discoverAppleTalkServers return value
        interface.setClasses(
            NSSet(array: [NSArray.self, XPCServerInfo.self]) as! Set<AnyHashable>,
            for: #selector(ClassicShareHelperProtocol.discoverAppleTalkServers(interface:timeout:reply:)),
            argumentIndex: 0,
            ofReply: true
        )
        newConnection.exportedInterface = interface
        newConnection.exportedObject = handler

        // Set up client interface for callbacks
        let clientInterface = NSXPCInterface(with: ClassicShareHelperClientProtocol.self)
        clientInterface.setClasses(
            NSSet(array: [XPCLogMessage.self]) as! Set<AnyHashable>,
            for: #selector(ClassicShareHelperClientProtocol.didReceiveLogMessage(_:)),
            argumentIndex: 0,
            ofReply: false
        )
        clientInterface.setClasses(
            NSSet(array: [NSArray.self, XPCConnectionInfo.self]) as! Set<AnyHashable>,
            for: #selector(ClassicShareHelperClientProtocol.didReceiveConnectionUpdate(_:)),
            argumentIndex: 0,
            ofReply: false
        )
        newConnection.remoteObjectInterface = clientInterface

        newConnection.invalidationHandler = { [weak handler, weak self] in
            handler?.handleConnectionInvalidated()
            LogStore.shared.unsubscribe(newConnection)
            LogStore.shared.decrementConnectionCount()
            self?.logger.info("XPC disconnected: \(connectionID)")
        }

        newConnection.resume()
        handler.xpcConnection = newConnection
        handler.connectionID = connectionID

        LogStore.shared.incrementConnectionCount()
        logger.info("XPC connected: \(connectionID)")

        return true
    }
}

// MARK: - Per-Connection Handler

/// Handles XPC requests for a single connection
/// Each XPC client gets its own instance with separate TCP state
final class ConnectionHandler: NSObject, ClassicShareHelperProtocol, @unchecked Sendable {
    private let logger = Logger(label: "com.retromount.app.helper.handler")

    /// Reference to the XPC connection for callbacks
    weak var xpcConnection: NSXPCConnection?

    /// Unique connection ID for logging
    var connectionID: String = "unknown"

    // MARK: - Connection Tracking

    /// Transport type: "tcp" or "ethertalk"
    private var transportType: String = ""

    /// Server address (host:port for TCP, network.node.socket for AppleTalk)
    private var serverAddress: String = ""

    /// When the connection was established
    private var connectedAt: Date?

    /// Whether a session is open (DSI OpenSession or ASP session)
    private var isSessionOpen: Bool = false

    /// Authenticated username (set via setConnectionInfo from FSKit extension)
    private var username: String = ""

    /// Track which transport is active
    private enum ActiveTransport {
        case none, tcp, appleTalk
    }
    private var activeTransport: ActiveTransport = .none

    // MARK: - DSI State

    /// DSI session for AFP over TCP communication
    private var dsiSession: DSISession?

    // MARK: - AppleTalk State

    /// AppleTalk transport for AFP over ASP/ATP communication
    private var appleTalkTransport: AppleTalkTransport?

    /// AppleTalk interface name (for connection info)
    private var appleTalkInterface: String = ""

    // MARK: - Connection Lifecycle

    func handleConnectionInvalidated() {
        logger.info("XPC connection invalidated")

        // Unregister from connection tracking
        LogStore.shared.unregisterConnection(id: connectionID)
        LogStore.shared.broadcastConnectionUpdate()

        // Disconnect active transport
        Task {
            switch activeTransport {
            case .tcp:
                await dsiSession?.disconnect()
                dsiSession = nil
            case .appleTalk:
                await appleTalkTransport?.disconnect()
                appleTalkTransport = nil
            case .none:
                break
            }
        }

        // Reset connection tracking state
        activeTransport = .none
        transportType = ""
        serverAddress = ""
        connectedAt = nil
        isSessionOpen = false
        username = ""
        appleTalkInterface = ""
    }

    // MARK: - AFP over TCP (DSI) - ClassicShareHelperProtocol

    nonisolated func connectTCP(host: String, port: UInt16, reply: @escaping (Bool, String?) -> Void) {
        logger.info("connectTCP: \(host):\(port)")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Bool, String?) -> Void).self)

        Task {
            do {
                let session = DSISession(host: host, port: port)
                try await session.connect()
                self.dsiSession = session
                self.activeTransport = .tcp

                // Track connection info
                self.transportType = "tcp"
                self.serverAddress = "\(host):\(port)"
                self.connectedAt = Date()
                self.isSessionOpen = false
                LogStore.shared.registerConnection(self, id: self.connectionID)
                LogStore.shared.broadcastConnectionUpdate()

                sendableReply(true, nil)
            } catch {
                sendableReply(false, error.localizedDescription)
            }
        }
    }

    nonisolated func disconnectTCP(reply: @escaping () -> Void) {
        logger.info("disconnectTCP")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable () -> Void).self)

        Task {
            await self.dsiSession?.disconnect()
            self.dsiSession = nil
            self.activeTransport = .none
            sendableReply()
        }
    }

    // MARK: - AFP over AppleTalk (ASP/ATP) - ClassicShareHelperProtocol

    nonisolated func connectAppleTalk(interface: String, serverNet: UInt16, serverNode: UInt8, serverSocket: UInt8, reply: @escaping (Bool, String?) -> Void) {
        logger.info("connectAppleTalk: interface=\(interface) server=\(serverNet).\(serverNode).\(serverSocket)")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Bool, String?) -> Void).self)

        Task {
            do {
                let serverSLS = AppleTalkAddress(network: serverNet, node: serverNode, socket: serverSocket)
                let transport = AppleTalkTransport(
                    interface: interface,
                    serverSLS: serverSLS,
                    sourceSocket: 244,
                    localNode: 1,
                    ioFactory: { LocalAppleTalkService() }
                )
                try await transport.connect()
                self.appleTalkTransport = transport
                self.appleTalkInterface = interface
                self.activeTransport = .appleTalk

                // Track connection info
                self.transportType = "ethertalk"
                self.serverAddress = "\(serverNet).\(serverNode).\(serverSocket)"
                self.connectedAt = Date()
                self.isSessionOpen = false
                LogStore.shared.registerConnection(self, id: self.connectionID)
                LogStore.shared.broadcastConnectionUpdate()

                sendableReply(true, nil)
            } catch {
                self.logger.error("connectAppleTalk failed: \(error.localizedDescription)")
                sendableReply(false, error.localizedDescription)
            }
        }
    }

    nonisolated func disconnectAppleTalk(reply: @escaping () -> Void) {
        logger.info("disconnectAppleTalk")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable () -> Void).self)

        Task {
            await self.appleTalkTransport?.disconnect()
            self.appleTalkTransport = nil
            self.activeTransport = .none
            sendableReply()
        }
    }

    nonisolated func getServerStatus(reply: @escaping (Data?, String?) -> Void) {
        logger.debug("getServerStatus")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Data?, String?) -> Void).self)

        Task {
            do {
                let data: Data
                switch self.activeTransport {
                case .tcp:
                    guard let session = self.dsiSession else {
                        sendableReply(nil, "Not connected")
                        return
                    }
                    data = try await session.getServerStatus()
                case .appleTalk:
                    guard let transport = self.appleTalkTransport else {
                        sendableReply(nil, "Not connected")
                        return
                    }
                    data = try await transport.getServerStatus()
                case .none:
                    sendableReply(nil, "Not connected")
                    return
                }
                sendableReply(data, nil)
            } catch {
                sendableReply(nil, error.localizedDescription)
            }
        }
    }

    nonisolated func openSession(reply: @escaping (Bool, String?) -> Void) {
        logger.debug("openSession")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Bool, String?) -> Void).self)

        Task {
            do {
                switch self.activeTransport {
                case .tcp:
                    guard let session = self.dsiSession else {
                        sendableReply(false, "Not connected")
                        return
                    }
                    try await session.openSession()
                case .appleTalk:
                    guard let transport = self.appleTalkTransport else {
                        sendableReply(false, "Not connected")
                        return
                    }
                    try await transport.openSession()
                case .none:
                    sendableReply(false, "Not connected")
                    return
                }
                self.isSessionOpen = true
                LogStore.shared.broadcastConnectionUpdate()
                sendableReply(true, nil)
            } catch {
                sendableReply(false, error.localizedDescription)
            }
        }
    }

    nonisolated func sendAFPCommand(_ commandData: Data, reply: @escaping (Data?, String?) -> Void) {
        // Log AFP command byte and first few bytes for debugging
        let cmdByte = commandData.first ?? 0
        let prefix = commandData.prefix(20)
        logger.trace("sendAFPCommand: cmd=\(cmdByte) (\(commandData.count) bytes) prefix=\(prefix.map { String(format: "%02x", $0) }.joined(separator: " "))")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Data?, String?) -> Void).self)

        Task {
            do {
                let data: Data
                switch self.activeTransport {
                case .tcp:
                    guard let session = self.dsiSession else {
                        sendableReply(nil, "Not connected")
                        return
                    }
                    data = try await session.sendAFPCommand(commandData)
                case .appleTalk:
                    guard let transport = self.appleTalkTransport else {
                        sendableReply(nil, "Not connected")
                        return
                    }
                    data = try await transport.sendAFPCommand(commandData)
                case .none:
                    sendableReply(nil, "Not connected")
                    return
                }
                sendableReply(data, nil)
            } catch {
                sendableReply(nil, error.localizedDescription)
            }
        }
    }

    nonisolated func sendAFPWrite(_ commandData: Data, writeData: Data, reply: @escaping (Data?, String?) -> Void) {
        logger.debug("sendAFPWrite: cmd=\(commandData.count), data=\(writeData.count) bytes")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Data?, String?) -> Void).self)

        Task {
            do {
                let data: Data
                switch self.activeTransport {
                case .tcp:
                    guard let session = self.dsiSession else {
                        sendableReply(nil, "Not connected")
                        return
                    }
                    data = try await session.sendAFPWrite(commandData, writeData: writeData)
                case .appleTalk:
                    guard let transport = self.appleTalkTransport else {
                        sendableReply(nil, "Not connected")
                        return
                    }
                    data = try await transport.sendAFPWrite(commandData, writeData: writeData)
                case .none:
                    sendableReply(nil, "Not connected")
                    return
                }
                sendableReply(data, nil)
            } catch {
                sendableReply(nil, error.localizedDescription)
            }
        }
    }

    // MARK: - Logging

    nonisolated func sendLog(level: String, category: String, message: String) {
        // Broadcast the log message from remote client (e.g., FSKit extension)
        let msg = XPCLogMessage(level: level, category: category, message: message)
        LogStore.shared.log(msg)
    }

    // MARK: - Monitoring

    nonisolated func subscribeToLogs(reply: @escaping ([XPCLogMessage]) -> Void) {
        guard let connection = xpcConnection else {
            reply([])
            return
        }
        LogStore.shared.subscribe(connection)
        reply(LogStore.shared.getAllLogs())
    }

    nonisolated func unsubscribeFromLogs(reply: @escaping () -> Void) {
        if let connection = xpcConnection {
            LogStore.shared.unsubscribe(connection)
        }
        reply()
    }

    nonisolated func getConnectionCount(reply: @escaping (Int) -> Void) {
        reply(LogStore.shared.connectionCount)
    }

    nonisolated func getActiveConnections(reply: @escaping ([XPCConnectionInfo]) -> Void) {
        reply(LogStore.shared.getActiveConnectionInfos())
    }

    // MARK: - AppleTalk Discovery

    nonisolated func discoverAppleTalkServers(interface: String, timeout: Double, reply: @escaping ([XPCServerInfo], String?) -> Void) {
        logger.info("discoverAppleTalkServers: interface=\(interface) timeout=\(timeout)")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable ([XPCServerInfo], String?) -> Void).self)

        Task {
            do {
                let io = LocalAppleTalkService()
                try await io.open(interface: interface, promiscuous: true)
                defer { Task { await io.close() } }

                // Acquire a local AppleTalk address via AARP
                let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
                try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

                // Build NBP lookup request for AFPServer
                let nbpRequest = NBPBuilder.lookupPacket(
                    object: "=",
                    type: "AFPServer",
                    zone: "*",
                    id: UInt8.random(in: 1...255),
                    address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
                )

                // Collect NBP responses
                var tuples: [NBPTuple] = []
                var seen: Set<String> = []
                let deadline = Date().addingTimeInterval(timeout)
                var lastLookup = Date.distantPast

                while Date() < deadline {
                    // Send NBP lookup every 2 seconds
                    if Date().timeIntervalSince(lastLookup) >= 2.0 {
                        // Broadcast to network 0 and local network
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

                    // Read responses
                    if let datagram = try await io.readDDP() {
                        guard datagram.protocolType == DDPConstants.protocolNBP else { continue }

                        let replyTuples = NBPParser.parseLookupReply(datagram.payload)
                        for tuple in replyTuples {
                            let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                            if !seen.contains(key) {
                                seen.insert(key)
                                tuples.append(tuple)
                            }
                        }
                    }
                }

                // Convert to XPCServerInfo
                let servers = tuples.map { tuple in
                    XPCServerInfo(
                        name: tuple.object,
                        type: tuple.type,
                        nbpZone: tuple.zone,
                        network: tuple.network,
                        node: tuple.node,
                        socket: tuple.socket,
                        tcpAddresses: []  // Could query GetStatus for TCP addresses
                    )
                }

                sendableReply(servers, nil)
            } catch {
                self.logger.error("discoverAppleTalkServers failed: \(error.localizedDescription)")
                sendableReply([], error.localizedDescription)
            }
        }
    }

    nonisolated func setConnectionInfo(username: String, reply: @escaping () -> Void) {
        self.username = username
        LogStore.shared.broadcastConnectionUpdate()
        reply()
    }

    /// Get connection info for this handler
    func getConnectionInfo() -> XPCConnectionInfo? {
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
