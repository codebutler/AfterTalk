// AFPProxyService.swift
// ClassicShare
//
// TCP proxy service that forwards connections from localhost to AFP servers
// This allows the sandboxed FSKit extension to connect through localhost
// while the main app handles the actual network routing

import Foundation
import Network
import os.log

/// Service that proxies AFP connections from localhost to remote servers
/// FSKit extensions have sandbox restrictions that prevent direct connections
/// to certain networks (like VM bridges). This proxy runs in the main app
/// which has fewer restrictions.
@MainActor
class AFPProxyService: ObservableObject {
    private let logger = Logger(subsystem: "com.classicshare.app", category: "proxy")

    /// Whether the proxy is currently running
    @Published private(set) var isRunning = false

    /// The local port the proxy is listening on
    @Published private(set) var localPort: UInt16 = 0

    /// The remote server being proxied
    @Published private(set) var remoteHost: String = ""
    @Published private(set) var remotePort: UInt16 = 548

    /// Number of active connections
    @Published private(set) var activeConnections = 0

    /// Error message if proxy failed to start
    @Published var errorMessage: String?

    private var listener: NWListener?
    private var connections: [ProxyConnection] = []

    // MARK: - Public API

    /// Start the proxy, listening on localhost and forwarding to the specified server
    /// - Parameters:
    ///   - host: Remote AFP server hostname or IP
    ///   - port: Remote AFP server port (default 548)
    ///   - localPort: Local port to listen on (0 = auto-assign)
    func start(forwardingTo host: String, port: UInt16 = 548, localPort: UInt16 = 0) throws {
        guard !isRunning else {
            logger.warning("Proxy already running")
            return
        }

        self.remoteHost = host
        self.remotePort = port

        // Create listener on localhost only
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        let port = localPort == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: localPort)!

        do {
            listener = try NWListener(using: parameters, on: port)
        } catch {
            logger.error("Failed to create listener: \(error.localizedDescription)")
            throw ProxyError.failedToListen(error)
        }

        listener?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.handleListenerState(state)
            }
        }

        listener?.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.handleNewConnection(connection)
            }
        }

        listener?.start(queue: .main)
        isRunning = true
        logger.info("Proxy starting, forwarding to \(host):\(self.remotePort)")
    }

    /// Stop the proxy
    func stop() {
        guard isRunning else { return }

        listener?.cancel()
        listener = nil

        // Close all active connections
        for connection in connections {
            connection.close()
        }
        connections.removeAll()

        isRunning = false
        localPort = 0
        activeConnections = 0
        logger.info("Proxy stopped")
    }

    /// Get the localhost URL for mounting via FSKit
    var mountURL: URL? {
        guard isRunning, localPort > 0 else { return nil }
        return URL(string: "csafp://127.0.0.1:\(localPort)/")
    }

    // MARK: - Private

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = listener?.port?.rawValue {
                self.localPort = port
                logger.info("Proxy listening on localhost:\(port)")
            }
        case .failed(let error):
            logger.error("Listener failed: \(error.localizedDescription)")
            errorMessage = "Proxy failed: \(error.localizedDescription)"
            stop()
        case .cancelled:
            logger.info("Listener cancelled")
        default:
            break
        }
    }

    private func handleNewConnection(_ incomingConnection: NWConnection) {
        logger.info("New connection from \(String(describing: incomingConnection.endpoint))")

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
    private let logger = Logger(subsystem: "com.classicshare.app", category: "proxy-conn")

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
            logger.debug("Connected to remote server")
            // Start forwarding data in both directions
            forwardData(from: incoming, to: outgoing!, label: "client->server")
            forwardData(from: outgoing!, to: incoming, label: "server->client")
        case .failed(let error):
            logger.error("Outgoing connection failed: \(error.localizedDescription)")
            close()
        case .cancelled:
            close()
        default:
            break
        }
    }

    private func handleIncomingState(_ state: NWConnection.State) {
        switch state {
        case .failed(let error):
            logger.error("Incoming connection failed: \(error.localizedDescription)")
            close()
        case .cancelled:
            close()
        default:
            break
        }
    }

    private func forwardData(from source: NWConnection, to dest: NWConnection, label: String) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            if let data = data, !data.isEmpty {
                dest.send(content: data, completion: .contentProcessed { sendError in
                    if let sendError = sendError {
                        self?.logger.error("\(label) send error: \(sendError.localizedDescription)")
                        self?.close()
                    } else {
                        // Continue forwarding
                        self?.forwardData(from: source, to: dest, label: label)
                    }
                })
            } else if isComplete {
                self?.logger.debug("\(label) connection complete")
                self?.close()
            } else if let error = error {
                self?.logger.error("\(label) receive error: \(error.localizedDescription)")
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
