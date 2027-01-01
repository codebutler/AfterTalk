// RemoteAdminEndpoint.swift
// AfterTalkDaemon
//
// The address of a daemon's remote management, as a person types it.

#if !os(WASI)

public import AppleTalkP2P
import Foundation

/// Where to reach a daemon directly, without the peer network.
///
/// `aft daemon run` can listen in two ways that speak different protocols:
/// - `--listen` and "Local network" in `daemon.json`: a WebSocket, normally with TLS.
///   Its address is a URL such as `wss://192.168.1.50:8749/ws`, see ``LANWebSocketClientConnector``.
/// - `--admin-port`: plain TCP. Its address is `host:port`, see ``LocalAdminControlClientConnector``.
///
/// The connection inside is authenticated and encrypted the same way in both.
public enum RemoteAdminEndpoint: Sendable, Equatable {
    /// The `--listen` port. `tlsFingerprint` is the SHA-256 fingerprint of the certificate to expect.
    case webSocket(url: String, tlsFingerprint: String?)
    /// The `--admin-port` port. `host` has no brackets, also when it is an IPv6 address.
    case tcp(host: String, port: UInt16)

    /// Reads `ws://` and `wss://` URLs, and `host:port` or `[IPv6 address]:port`.
    public init(_ text: String, tlsFingerprint: String? = nil) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fingerprint = tlsFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let givenFingerprint = fingerprint?.isEmpty == false ? fingerprint : nil
        if text.contains("://") {
            guard let url = URLComponents(string: text), let scheme = url.scheme?.lowercased(),
                  scheme == "ws" || scheme == "wss", url.host?.isEmpty == false else {
                throw DaemonError.invalidArgument("Invalid address '\(text)'. \(Self.expectedForms)")
            }
            guard scheme == "wss" || givenFingerprint == nil else {
                throw DaemonError.invalidArgument("A TLS fingerprint needs a wss:// address, '\(text)' has no TLS.")
            }
            self = .webSocket(url: text, tlsFingerprint: givenFingerprint)
            return
        }
        // RFC 3986, section 3.2.2: an IPv6 address stands in brackets, as in [fe80::1]:8750.
        guard let url = URLComponents(string: "//" + text),
              let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), !host.isEmpty,
              let port = url.port.flatMap(UInt16.init(exactly:)), port != 0,
              url.path.isEmpty, url.user == nil, url.query == nil, url.fragment == nil else {
            throw DaemonError.invalidArgument("Invalid address '\(text)'. \(Self.expectedForms)")
        }
        guard givenFingerprint == nil else {
            throw DaemonError.invalidArgument("A TLS fingerprint needs a wss:// address, such as wss://\(text)/ws.")
        }
        self = .tcp(host: host, port: port)
    }

    private static let expectedForms =
        "Expected wss://host:port/ws for a daemon that runs with --listen, or host:port for its --admin-port."

    /// Pairs with the single-use `pairingKey`.
    public func connectAndPair(
        clientIdentity: NodeIdentity, clientLabel: String, pairingKey: AdminPairingKey
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        switch self {
        case .webSocket(let url, let fingerprint):
            try await LANWebSocketClientConnector.connectAndPair(
                webSocketURL: url, clientIdentity: clientIdentity, clientLabel: clientLabel,
                pairingKey: pairingKey, expectedTLSFingerprint: fingerprint
            )
        case .tcp(let host, let port):
            try await LocalAdminControlClientConnector.connectAndPair(
                host: host, port: port, clientIdentity: clientIdentity, clientLabel: clientLabel,
                pairingKey: pairingKey
            )
        }
    }

    /// Connects to a daemon that already knows `clientIdentity`.
    public func connectAuthenticated(
        clientIdentity: NodeIdentity, daemonPeerID: String
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        switch self {
        case .webSocket(let url, let fingerprint):
            try await LANWebSocketClientConnector.connectAuthenticated(
                webSocketURL: url, clientIdentity: clientIdentity, daemonPeerID: daemonPeerID,
                expectedTLSFingerprint: fingerprint
            )
        case .tcp(let host, let port):
            try await LocalAdminControlClientConnector.connectAuthenticated(
                host: host, port: port, clientIdentity: clientIdentity, daemonPeerID: daemonPeerID
            )
        }
    }
}

#endif
