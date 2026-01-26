// AFPProxyService.swift
// AfterTalk
//
// Proxy service that forwards connections from the FSKit extension to AFP servers
// Supports both TCP (localhost) and Unix domain socket (app group container) modes
// The Unix socket mode allows the sandboxed FSKit extension to connect via app groups

import Foundation
import Network
import Logging

/// Service that proxies AFP connections to remote servers
/// FSKit extensions have sandbox restrictions that prevent direct connections
/// to local networks. This proxy runs in the main app which has Local Network permission.
@MainActor
class AFPProxyService: ObservableObject {
    private let logger = Logger(label: "com.codebutler.aftertalk.app.proxy")

    /// App group identifier for Unix socket path
    static let appGroupID = "ZJ9GEQ36AH.com.codebutler.aftertalk"

    /// Socket filename in the app group container
    static let socketFilename = "afpproxy.sock"

    /// Whether the proxy is currently running
    @Published private(set) var isRunning = false

    /// The local port the proxy is listening on (TCP mode)
    @Published private(set) var localPort: UInt16 = 0

    /// The Unix socket path (Unix socket mode)
    @Published private(set) var socketPath: String?

    /// The remote server being proxied
    @Published private(set) var remoteHost: String = ""
    @Published private(set) var remotePort: UInt16 = 548

    /// Number of active connections
    @Published private(set) var activeConnections = 0

    /// Error message if proxy failed to start
    @Published var errorMessage: String?

    private var tcpListener: NWListener?
    private var unixListener: NWListener?
    private var connections: [ProxyConnection] = []

    // MARK: - App Group Container

    /// Get the app group container URL
    static var appGroupContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// Get the Unix socket path in the app group container
    static var unixSocketPath: String? {
        appGroupContainerURL?.appendingPathComponent(socketFilename).path
    }

    // MARK: - Public API

    /// Start the proxy, listening on both localhost TCP and Unix socket
    /// - Parameters:
    ///   - host: Remote AFP server hostname or IP
    ///   - port: Remote AFP server port (default 548)
    ///   - localPort: Local TCP port to listen on (0 = auto-assign)
    func start(forwardingTo host: String, port: UInt16 = 548, localPort: UInt16 = 0) throws {
        guard !isRunning else {
            logger.warning("Proxy already running")
            return
        }

        self.remoteHost = host
        self.remotePort = port

        // Start TCP listener on localhost
        try startTCPListener(localPort: localPort)

        // Start Unix socket listener in app group container
        startUnixSocketListener()

        isRunning = true
        logger.info("Proxy starting, forwarding to \(host):\(self.remotePort)")
    }

    /// Start only the Unix socket listener (for app group communication)
    func startUnixSocket(forwardingTo host: String, port: UInt16 = 548) throws {
        guard !isRunning else {
            logger.warning("Proxy already running")
            return
        }

        self.remoteHost = host
        self.remotePort = port

        startUnixSocketListener()

        if unixListener != nil {
            isRunning = true
            logger.info("Unix socket proxy starting, forwarding to \(host):\(self.remotePort)")
        } else {
            throw ProxyError.failedToListen(NSError(domain: "AFPProxy", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create Unix socket listener"]))
        }
    }

    private func startTCPListener(localPort: UInt16) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        let port = localPort == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: localPort)!

        do {
            tcpListener = try NWListener(using: parameters, on: port)
        } catch {
            logger.error("Failed to create TCP listener: \(error.localizedDescription)")
            throw ProxyError.failedToListen(error)
        }

        tcpListener?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.handleTCPListenerState(state)
            }
        }

        tcpListener?.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.handleNewConnection(connection, source: "TCP")
            }
        }

        tcpListener?.start(queue: .main)
    }

    private func startUnixSocketListener() {
        guard let socketPath = Self.unixSocketPath else {
            logger.error("Could not get app group container path for Unix socket")
            return
        }

        // Remove existing socket file if present
        try? FileManager.default.removeItem(atPath: socketPath)

        // Ensure the directory exists
        if let containerURL = Self.appGroupContainerURL {
            try? FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
        }

        // Create parameters for Unix socket (using default stream protocol)
        let parameters = NWParameters()
        parameters.allowLocalEndpointReuse = true
        // Explicitly set required local endpoint for Unix socket
        parameters.requiredLocalEndpoint = NWEndpoint.unix(path: socketPath)

        do {
            // For Unix socket, use .any port and set endpoint via parameters
            unixListener = try NWListener(using: parameters)
        } catch {
            logger.error("Failed to create Unix socket listener: \(error.localizedDescription)")
            return
        }

        unixListener?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.handleUnixListenerState(state)
            }
        }

        unixListener?.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.handleNewConnection(connection, source: "Unix")
            }
        }

        unixListener?.start(queue: .main)
        self.socketPath = socketPath
    }

    /// Stop the proxy
    func stop() {
        guard isRunning else { return }

        tcpListener?.cancel()
        tcpListener = nil

        unixListener?.cancel()
        unixListener = nil

        // Clean up Unix socket file
        if let socketPath = socketPath {
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        // Close all active connections
        for connection in connections {
            connection.close()
        }
        connections.removeAll()

        isRunning = false
        localPort = 0
        socketPath = nil
        activeConnections = 0
        logger.info("Proxy stopped")
    }

    /// Get the localhost URL for mounting via FSKit (TCP mode)
    var mountURL: URL? {
        guard isRunning, localPort > 0 else { return nil }
        return URL(string: "aft://127.0.0.1:\(localPort)/")
    }

    /// Get the Unix socket URL for mounting via FSKit (app group mode)
    var unixSocketURL: URL? {
        guard isRunning, let path = socketPath else { return nil }
        // Use a custom URL scheme that the extension can parse
        return URL(string: "aft-unix://\(path)/")
    }

    // MARK: - Private

    private func handleTCPListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = tcpListener?.port?.rawValue {
                self.localPort = port
                logger.info("Proxy TCP listener ready on localhost:\(port)")
            }
        case .failed(let error):
            logger.error("TCP listener failed: \(error.localizedDescription)")
            errorMessage = "TCP proxy failed: \(error.localizedDescription)"
        case .cancelled:
            logger.info("TCP listener cancelled")
        default:
            break
        }
    }

    private func handleUnixListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            logger.info("Proxy Unix socket listener ready at \(self.socketPath ?? "unknown")")
        case .failed(let error):
            logger.error("Unix socket listener failed: \(error.localizedDescription)")
            // Don't set errorMessage - Unix socket is optional/fallback
        case .cancelled:
            logger.info("Unix socket listener cancelled")
        default:
            break
        }
    }

    private func handleNewConnection(_ incomingConnection: NWConnection, source: String) {
        logger.critical("Proxy: New \(source) connection from \(String(describing: incomingConnection.endpoint)), total connections: \(self.connections.count + 1)")

        let proxyConnection = ProxyConnection(
            incoming: incomingConnection,
            remoteHost: remoteHost,
            remotePort: remotePort
        )

        proxyConnection.onClose = { [weak self] conn in
            Task { @MainActor in
                self?.connections.removeAll { $0 === conn }
                self?.activeConnections = self?.connections.count ?? 0
            }
        }

        connections.append(proxyConnection)
        activeConnections = connections.count

        proxyConnection.start()
    }
}

// MARK: - Proxy Connection

/// Handles a single proxied connection
private final class ProxyConnection: @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.app.proxy-conn")

    private let incoming: NWConnection
    private var outgoing: NWConnection?
    private let remoteHost: String
    private let remotePort: UInt16

    var onClose: ((ProxyConnection) -> Void)?

    init(incoming: NWConnection, remoteHost: String, remotePort: UInt16) {
        self.incoming = incoming
        self.remoteHost = remoteHost
        self.remotePort = remotePort
    }

    func start() {
        // Connect to remote server
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(remoteHost),
            port: NWEndpoint.Port(rawValue: remotePort)!
        )
        outgoing = NWConnection(to: endpoint, using: .tcp)

        outgoing?.stateUpdateHandler = { [weak self] state in
            self?.handleOutgoingState(state)
        }

        incoming.stateUpdateHandler = { [weak self] state in
            self?.handleIncomingState(state)
        }

        outgoing?.start(queue: .main)
        incoming.start(queue: .main)
    }

    func close() {
        incoming.cancel()
        outgoing?.cancel()
        onClose?(self)
    }

    private func handleOutgoingState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            logger.critical("Proxy: Connected to remote server \(self.remoteHost):\(self.remotePort)")
            // Start forwarding data in both directions
            forwardData(from: incoming, to: outgoing!, isClientToServer: true)
            forwardData(from: outgoing!, to: incoming, isClientToServer: false)
        case .failed(let error):
            logger.critical("Proxy: Outgoing connection to \(self.remoteHost):\(self.remotePort) failed: \(String(describing: error))")
            close()
        case .cancelled:
            logger.critical("Proxy: Outgoing connection cancelled")
            close()
        default:
            break
        }
    }

    private func handleIncomingState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            logger.critical("Proxy: Incoming connection ready")
        case .failed(let error):
            logger.critical("Proxy: Incoming connection failed: \(String(describing: error))")
            close()
        case .cancelled:
            logger.critical("Proxy: Incoming connection cancelled")
            close()
        default:
            break
        }
    }

    private func forwardData(from source: NWConnection, to dest: NWConnection, isClientToServer: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            if let data = data, !data.isEmpty {
                if isClientToServer {
                    self?.logger.critical("Proxy: client->server forwarding \(data.count) bytes")
                } else {
                    self?.logger.critical("Proxy: server->client forwarding \(data.count) bytes")
                }
                dest.send(content: data, completion: .contentProcessed { sendError in
                    if let sendError = sendError {
                        if isClientToServer {
                            self?.logger.critical("Proxy: client->server send error: \(String(describing: sendError))")
                        } else {
                            self?.logger.critical("Proxy: server->client send error: \(String(describing: sendError))")
                        }
                        self?.close()
                    } else {
                        // Continue forwarding
                        self?.forwardData(from: source, to: dest, isClientToServer: isClientToServer)
                    }
                })
            } else if isComplete {
                if isClientToServer {
                    self?.logger.critical("Proxy: client->server EOF (FSKit extension closed connection)")
                } else {
                    self?.logger.critical("Proxy: server->client EOF (AFP server closed connection)")
                }
                self?.close()
            } else if let error = error {
                if isClientToServer {
                    self?.logger.critical("Proxy: client->server receive error: \(String(describing: error))")
                } else {
                    self?.logger.critical("Proxy: server->client receive error: \(String(describing: error))")
                }
                self?.close()
            }
        }
    }
}

// MARK: - Errors

enum ProxyError: LocalizedError {
    case failedToListen(Error)
    case notRunning

    var errorDescription: String? {
        switch self {
        case .failedToListen(let error):
            return "Failed to start proxy: \(error.localizedDescription)"
        case .notRunning:
            return "Proxy is not running"
        }
    }
}
