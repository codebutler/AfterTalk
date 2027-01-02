// RetroHTTPProxyServer.swift
// RetroProxy
//
// Cross-platform HTTP/1.0–1.1 forward proxy (RFC 9110 / RFC 9112) tailored for
// Classic Mac OS browsers (Netscape Navigator, Internet Explorer, MacWeb, Classilla,
// iCab). Terminates modern TLS 1.2/1.3 (RFC 8446) upstream via SwiftNIO + NIOSSL,
// uses an O(n) incremental HTTP response parser (with RFC 9110 §15.2 1xx handling),
// decompresses gzip/deflate (RFC 1950–1952), applies DOM-based TLS downgrade / Retro /
// Wayback rewrites with explicit TLS port tracking and credential stripping, and
// serves clean uncompressed HTTP/1.0–1.1 plaintext responses downstream.

public import Foundation
import Logging
#if !os(WASI)
import HybridCrypto
import Utilities
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#endif

private let httpProxyLogger = Logger(label: "com.codebutler.aftertalk.retroproxy.http")

/// Lifecycle and upstream transport errors emitted by ``RetroHTTPProxyServer`` and
/// ``RetroTLSBridgeServer``.
public enum RetroProxyServerError: Error, LocalizedError, Equatable, Sendable {
    /// Server sockets are unavailable on this build target (e.g. WASI).
    case unsupportedPlatform
    /// `start()` was called while the server already holds active listening sockets.
    case alreadyRunning
    /// Local TCP listener failed to bind the requested host/port.
    case invalidBindAddress(String)
    /// Outbound TCP or TLS connection to the upstream origin failed.
    case upstreamConnectionFailed(String)
    /// The upstream server closed the connection before its response was complete.
    case upstreamClosed
    /// Upstream origin failed to complete its response or handshake within the configured timeout.
    case upstreamTimeout
    /// Configured Wayback Machine date pin failed ``WaybackURLRewriter/isValidDatePin(_:)``.
    case invalidWaybackDate(String)
    /// The destination is this computer or a link-local address, which clients may not reach
    /// through the proxy (``RetroHTTPProxyConfiguration/allowLocalDestinations``).
    case destinationNotAllowed(String)
    /// The destination is the proxy's own listener.
    case destinationIsProxy
    /// Converting the response took longer than any real page needs.
    case conversionTooLong

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "RetroProxy server networking is not supported on this platform."
        case .alreadyRunning:
            return "Server is already running."
        case .invalidBindAddress(let addr):
            return "Could not bind to address \(addr)."
        case .upstreamConnectionFailed(let detail):
            return "Upstream connection failed: \(detail)"
        case .conversionTooLong:
            return "The page takes too long to convert."
        case .upstreamClosed:
            return "The server closed the connection before completing its response."
        case .upstreamTimeout:
            return "Upstream server timed out."
        case .invalidWaybackDate(let date):
            return "Invalid Wayback Machine date '\(date)'. Expected YYYYMMDD (e.g. 19991231)."
        case .destinationNotAllowed(let host):
            return "\(host) is an address of the computer running the proxy or of its own network link. The proxy does not connect clients to it."
        case .destinationIsProxy:
            return "The request names the proxy itself."
        }
    }
}

#if !os(WASI)

/// Lets old browsers open today's web pages: it fetches them over HTTPS and hands them on as simple HTTP.
///
/// Request lifecycle per client connection:
/// 1. ``HTTPProxyClientHandler`` frames the incoming client request using ``HTTPWireParser``.
///    Active connection accounting is bound to `channel.closeFuture` so `activeConnections`
///    decrements reliably even when the handler is removed for `HTTP CONNECT` tunnels.
/// 2. Standard HTTP requests resolve their target ``HTTPTargetEndpoint`` and apply:
///    - Wayback pinning (``RetroTransformMode/wayback``), stripping origin credentials
///      (`Cookie`, `Authorization`, `Proxy-Authorization`) so private session tokens never
///      leak to `web.archive.org`.
///    - Previously downgraded HTTPS authorities (including explicit non-80 TLS ports such
///      as `:8443` and `:443`) , upgrading them back to HTTPS
///      upstream automatically.
///    - Optimistic `http://` (port 80) → `https://` (port 443) upgrade when
///      `configuration.upgradeHTTPToHTTPS` is enabled, with plaintext fallback if TLS fails.
/// 3. Same-host `http://` → `https://` 3xx redirects (and Wayback archive snapshot
///    redirects) are followed internally (up to 4 hops) and cached in `httpsAuthorities`,
///    preventing infinite redirect loops when `Location: https://...` is rewritten to `http://`.
/// 4. ``transformResponse(_:originalEndpoint:clientHTTPVersion:isHeadRequest:configuration:onDowngradedAuthority:)``
///    inflates `gzip`/`deflate` (failing with `502 Bad Gateway` on corrupt compression rather
///    than forwarding compressed bytes), rewrites `Location`/`Set-Cookie`, runs `SwiftSoup` DOM
///    rewriting or Retro simplification with strict charset agreement, and optionally
///    transcodes modern images via ``RetroImageTranscoder``.
public actor RetroHTTPProxyServer {
    /// Active proxy configuration (transform mode, Wayback date, upgrade/transcode flags
    /// may be updated live via ``updateConfiguration(_:)``).
    public private(set) var configuration: RetroHTTPProxyConfiguration
    /// Thread-safe ring buffer recording every proxied HTTP request and CONNECT tunnel.
    public nonisolated let logBuffer: RetroProxyLogBuffer

    private var group: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    private var boundPort: UInt16 = 0
    private var activeConnections: Int = 0
    private var totalRequests: UInt64 = 0
    private var totalBytesTransferred: UInt64 = 0
    /// Hosts that have answered over HTTPS. The browser asks for them with `http://`, but the proxy never does.
    private var httpsAuthorities: Set<HTTPSAuthorityKey> = []
    /// Hosts that a page or redirect named with `https://`, which the proxy changed to `http://`. HTTPS is tried
    /// first. Any page can name any host, so this says nothing about whether HTTPS works there.
    private var linkedHTTPSAuthorities: Set<HTTPSAuthorityKey> = []
    /// Where pages send forms with `https://`. These are never sent in the clear. Other forms of the same site may be.
    private var httpsForms: Set<HTTPSAuthorityKey> = []
    /// Whether `httpsForms` has become too long to tell the forms of a site apart.
    private var remembersWholeSites = false
    /// Hosts with port that recently took no HTTPS connection, and pages whose HTTPS site sent the client back to HTTP, with
    /// the time until which that is believed. Without this, every request to a host that ignores port 443 would
    /// first wait for the connect timeout.
    private var plainHTTPTargets: [String: ContinuousClock.Instant] = [:]
    private static let plainHTTPMemory = Duration.seconds(600)

    /// Name of this proxy in `Via` headers (RFC 9110 §7.6.3). It is random so that only this
    /// instance's own requests, coming back through some detour, count as a loop.
    private let viaPseudonym = "aftertalk-\(UInt32.random(in: .min ... .max))"
    fileprivate nonisolated let limits: Limits
    fileprivate nonisolated let connectionLimiter: ConnectionLimiter
    /// Bounds the connections that wait for the client to close after a response. Refused clients
    /// are not in ``connectionLimiter``, so they need a bound of their own.
    fileprivate nonisolated let lingerLimiter: ConnectionLimiter

    /// Time and connection limits and the standard ports. Fixed for users; tests use shorter
    /// times and unprivileged ports.
    struct Limits: Sendable {
        var clientConnections = RetroProxyDefaults.maxClientConnections
        /// A client that sends nothing for this long before its request is complete, or accepts
        /// no data for this long afterwards, is disconnected.
        var clientIdle: TimeAmount = .seconds(120)
        /// A `CONNECT` tunnel without traffic in either direction for this long is closed.
        var tunnelIdle: TimeAmount = .minutes(30)
        /// How long a client may take to close its side after a response (RFC 9112 §9.6).
        var lingeringClose: TimeAmount = .seconds(2)
        var httpPort: UInt16 = 80
        var httpsPort: UInt16 = 443
        /// How long the conversion of one response may take. Large real pages take a few seconds.
        var conversion: Duration = .seconds(30)
        /// How many places that take forms over HTTPS are remembered.
        var rememberedForms = 65_536
    }

    /// Creates a new ``RetroHTTPProxyServer`` with the given configuration and shared log buffer.
    public init(
        configuration: RetroHTTPProxyConfiguration = RetroHTTPProxyConfiguration(),
        logBuffer: RetroProxyLogBuffer = RetroProxyLogBuffer()
    ) {
        self.init(configuration: configuration, logBuffer: logBuffer, limits: Limits())
    }

    init(configuration: RetroHTTPProxyConfiguration, logBuffer: RetroProxyLogBuffer = RetroProxyLogBuffer(), limits: Limits) {
        self.configuration = configuration
        self.logBuffer = logBuffer
        self.limits = limits
        self.connectionLimiter = ConnectionLimiter(limit: limits.clientConnections)
        self.lingerLimiter = ConnectionLimiter(limit: limits.clientConnections)
    }

    /// `true` while the TCP listening socket is bound and accepting Classic Mac connections.
    public var isRunning: Bool {
        serverChannel != nil
    }

    /// Applies updated runtime transformation settings (mode, Wayback date, image transcoding)
    /// to subsequent requests without restarting the listener.
    /// - Throws: ``RetroProxyServerError/invalidWaybackDate(_:)``, and the old settings stay.
    public func updateConfiguration(_ newConfig: RetroHTTPProxyConfiguration) throws {
        try Self.checkWaybackDate(of: newConfig)
        self.configuration = newConfig
    }

    /// Returns a point-in-time ``RetroHTTPProxyStats`` snapshot of active connections and totals.
    public func stats() -> RetroHTTPProxyStats {
        RetroHTTPProxyStats(
            activeConnections: activeConnections,
            totalRequests: totalRequests,
            totalBytesTransferred: totalBytesTransferred,
            boundPort: boundPort
        )
    }

    /// Without a valid date the proxy could only show today's web.
    private static func checkWaybackDate(of configuration: RetroHTTPProxyConfiguration) throws {
        if configuration.transformMode == .wayback, !WaybackURLRewriter.isValidDatePin(configuration.waybackDate) {
            throw RetroProxyServerError.invalidWaybackDate(configuration.waybackDate)
        }
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Binds the TCP listening socket on `configuration.bindHost:configuration.port` and
    /// returns the actual bound port (supporting ephemeral port `0` in tests).
    @discardableResult
    public func start() async throws -> UInt16 {
        guard serverChannel == nil, !isStarting else {
            throw RetroProxyServerError.alreadyRunning
        }

        try Self.checkWaybackDate(of: configuration)

        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let elg = MultiThreadedEventLoopGroup(numberOfThreads: max(2, min(4, System.coreCount)))

        let serverRef = self
        let bootstrap = ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    // Not Sendable, so it is added on the event loop itself.
                    try channel.pipeline.syncOperations.addHandlers([
                        IdleStateHandler(allTimeout: serverRef.limits.clientIdle),
                        HTTPProxyClientHandler(server: serverRef),
                    ])
                }
            }

        do {
            let channel = try await bootstrap.bind(
                host: configuration.bindHost,
                port: Int(configuration.port)
            ).get()
            guard lifecycleGeneration == gen else {
                try? await channel.close().get()
                try? await elg.shutdownGracefully()
                throw CancellationError()
            }
            self.group = elg
            self.serverChannel = channel
            let actualPort = UInt16(channel.localAddress?.port ?? Int(configuration.port))
            self.boundPort = actualPort
            httpProxyLogger.info("Retro HTTP Proxy listening on \(configuration.bindHost):\(actualPort) [mode=\(configuration.transformMode.rawValue)]")
            return actualPort
        } catch {
            try? await elg.shutdownGracefully()
            throw error
        }
    }

    /// Closes the listening socket and gracefully shuts down the SwiftNIO event loop group.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        if let ch = serverChannel {
            serverChannel = nil
            try? await ch.close().get()
        }
        if let elg = group {
            group = nil
            try? await elg.shutdownGracefully()
        }
        boundPort = 0
        activeConnections = 0
    }

    // MARK: - Connection Accounting & HTTPS Authority Cache

    fileprivate func incrementActiveConnections() {
        activeConnections += 1
    }

    fileprivate func decrementActiveConnections() {
        activeConnections = max(0, activeConnections - 1)
    }

    fileprivate func recordRequest(bytes: UInt64) {
        totalRequests &+= 1
        totalBytesTransferred &+= bytes
    }

    /// Records a downgraded HTTPS authority (`host` + rewritten HTTP `port`) so follow-up
    /// plaintext requests to `http://host:port/...` (including explicit `:8443` or `:443`)
    /// are upgraded back to HTTPS upstream.
    public func rememberHTTPSAuthority(_ authority: HTTPSAuthorityKey) {
        // Bound cache size cleanly so long-lived daemons cannot grow memory unboundedly.
        if httpsAuthorities.count >= 4096 && !httpsAuthorities.contains(authority) {
            httpsAuthorities.removeAll(keepingCapacity: true)
        }
        httpsAuthorities.insert(authority)
    }

    /// Remember that `authority` was linked with `https://`.
    func rememberHTTPSLink(to authority: HTTPSAuthorityKey) {
        // No longer name can exist (RFC 1035 §2.3.4).
        guard authority.host.utf8.count <= 255 else { return }
        if linkedHTTPSAuthorities.count >= 4096 { linkedHTTPSAuthorities.removeAll(keepingCapacity: true) }
        linkedHTTPSAuthorities.insert(authority.withoutForm)
        guard authority.formPath != nil else { return }
        // Forgetting a form could send it in the clear. So a full list first stops telling the forms of a site apart,
        // and then only gives up one site for each new one.
        if httpsForms.count >= limits.rememberedForms, !remembersWholeSites {
            remembersWholeSites = true
            httpsForms = Set(httpsForms.map(\.withAnyForm))
        }
        let form = remembersWholeSites ? authority.withAnyForm : authority
        guard !httpsForms.contains(form) else { return }
        if httpsForms.count >= limits.rememberedForms, let other = httpsForms.first { httpsForms.remove(other) }
        httpsForms.insert(form)
    }

    /// Whether a page or redirect named `endpoint` with `https://` as the place to send a form to.
    private func isHTTPSForm(_ endpoint: HTTPTargetEndpoint) -> Bool {
        httpsForms.contains(HTTPSAuthorityKey(formAt: endpoint))
            || httpsForms.contains(HTTPSAuthorityKey(formAt: endpoint).withAnyForm)
    }

    /// The port for HTTPS at an address with the port `port`: the standard port of HTTP stands for the standard port of
    /// HTTPS, and any other port for itself, such as :8443.
    private func httpsPort(for port: UInt16) -> UInt16 {
        port == limits.httpPort ? limits.httpsPort : port
    }

    /// Whether the host has answered over HTTPS.
    private func usesHTTPS(host: String, port: UInt16) -> Bool {
        httpsAuthorities.contains(HTTPSAuthorityKey(host: host, port: port))
    }

    /// - Parameter target: The ``plainKey(of:)`` of a host that takes no HTTPS connections, or the absolute URL of a single page
    ///   that its HTTPS site sends back to HTTP. The other pages of that site are still fetched over HTTPS.
    private func rememberPlainHTTP(_ target: String) {
        if plainHTTPTargets.count >= 4096 { plainHTTPTargets.removeAll(keepingCapacity: true) }
        plainHTTPTargets[target] = .now + Self.plainHTTPMemory
    }

    private static func plainKey(of endpoint: HTTPTargetEndpoint) -> String {
        "\(endpoint.host.lowercased()):\(endpoint.port)"
    }

    /// Whether `endpoint` is known to need plain HTTP.
    ///
    /// - Parameter trustsFailedConnections: Whether a host counts that took no HTTPS connection. Someone who blocks the
    ///   HTTPS port can cause that, while a redirect to HTTP came from the site itself.
    private func isPlainHTTP(_ endpoint: HTTPTargetEndpoint, trustsFailedConnections: Bool = true) -> Bool {
        let host = trustsFailedConnections ? [Self.plainKey(of: endpoint)] : []
        return (host + [endpoint.absoluteURLString]).contains { target in
            guard let until = plainHTTPTargets[target] else { return false }
            if until > .now { return true }
            plainHTTPTargets[target] = nil
            return false
        }
    }

    /// Whether a site that was asked over HTTPS on the proxy's own initiative (`current`) sends the client back to the
    /// HTTP address it had asked for (`original`).
    private static func isReturnToHTTP(
        _ redirect: HTTPTargetEndpoint, original: HTTPTargetEndpoint, current: HTTPTargetEndpoint
    ) -> Bool {
        original.scheme == "http" && current.scheme == "https" && redirect.scheme == "http" &&
            redirect.host.lowercased() == original.host.lowercased() &&
            redirect.port == original.port && redirect.pathAndQuery == original.pathAndQuery
    }

    // MARK: - Core Proxy Pipeline

    /// One request on its way through the proxy.
    private struct Exchange {
        let request: HTTPRequest
        /// The address that the browser asked for.
        let originalEndpoint: HTTPTargetEndpoint
        let origin: Origin
        /// Other requests may have side effects, so they are never sent twice.
        let isRepeatable: Bool
        /// Whether it sends a form that a page names with `https://`.
        let isHTTPSForm: Bool

        var configuration: RetroHTTPProxyConfiguration { origin.configuration }
        /// The web archive gets no cookies and passwords.
        var stripsCredentials: Bool { configuration.transformMode == .wayback }
    }

    /// The last answer to a request, and how it was fetched.
    private struct Answer {
        var response: HTTPResponse
        var endpoint: HTTPTargetEndpoint
        /// Whether the last fetch left out cookies and passwords; a repeat of it must do the same.
        var strippedCredentials: Bool
        /// The browser's request, with the cookies of redirects that the proxy followed.
        var request: HTTPRequest
    }

    /// Fetches from origins with the settings of one request.
    private struct Origin: Sendable {
        let access: UpstreamAccess
        let via: String
        let configuration: RetroHTTPProxyConfiguration
        /// The address of a page that came over HTTPS is not told to anyone over HTTP (RFC 9110 §10.1.3). To the browser
        /// both look like HTTP.
        let isRefererPrivate: Bool
        let eventLoopGroup: any EventLoopGroup

        func fetch(
            _ request: HTTPRequest, from endpoint: HTTPTargetEndpoint, stripCredentials: Bool
        ) async throws -> HTTPResponse {
            var request = request
            // A part of a compressed file can't be unpacked, and the browser counts unpacked bytes.
            let isForPart = request.headerValue(named: "Range") != nil
            if isRefererPrivate, endpoint.scheme == "http" { request.headers.removeAll { $0.name.lowercased() == "referer" } }
            return try await RetroHTTPProxyServer.fetchUpstream(
                request: request,
                endpoint: endpoint,
                access: access,
                via: via,
                allowInsecureTLS: configuration.allowInsecureUpstreamTLS,
                stripCredentials: stripCredentials,
                acceptEncoding: isForPart ? "identity" : "gzip, deflate",
                timeoutSeconds: configuration.connectTimeoutSeconds,
                maxBodyBytes: configuration.maxBodyBytes,
                eventLoopGroup: eventLoopGroup
            )
        }
    }

    /// Executes one proxied HTTP transaction: resolves destination, strips credentials
    /// when rerouting to Wayback, upgrades known/default HTTPS authorities, follows
    /// internal scheme-upgrade redirects, transforms the response, and records telemetry.
    fileprivate func processRequest(
        _ received: HTTPRequest,
        clientAddress: String,
        eventLoopGroup: any EventLoopGroup
    ) async -> HTTPResponse {
        let request = RetroFormCharset.restoreForm(in: received)
        let cfg = self.configuration

        // An earlier hop was this proxy (RFC 9110 §7.6.3).
        if request.headers.contains(where: { $0.name.lowercased() == "via" && $0.value.contains(viaPseudonym) }) {
            return answerLocally(
                .plainError(
                    statusCode: 502,
                    title: "Bad Gateway",
                    message: "The request came back to the proxy it was sent from.",
                    clientHTTPVersion: request.version
                ),
                to: request, clientAddress: clientAddress
            )
        }
        // Without an absolute URL and a Host header, the request is for the proxy itself: somebody
        // typed its address into a browser.
        if request.target.hasPrefix("/"), (request.headerValue(named: "Host") ?? "").isEmpty {
            return answerLocally(Self.statusPage(clientHTTPVersion: request.version), to: request, clientAddress: clientAddress)
        }

        let originalEndpoint: HTTPTargetEndpoint
        do {
            originalEndpoint = try request.resolvedEndpoint()
        } catch {
            return answerLocally(
                .plainError(
                    statusCode: 400,
                    title: "Bad Request",
                    message: "Could not determine target URL: \(error.localizedDescription)",
                    clientHTTPVersion: request.version
                ),
                to: request, clientAddress: clientAddress
            )
        }

        let isRepeatable = request.method == "GET" || request.method == "HEAD"
        let exchange = Exchange(
            request: request,
            originalEndpoint: originalEndpoint,
            origin: Origin(
                access: UpstreamAccess(allowLocalDestinations: cfg.allowLocalDestinations, proxyPort: boundPort),
                via: viaPseudonym,
                configuration: cfg,
                isRefererPrivate: request.headerValue(named: "Referer").flatMap(HTTPTargetEndpoint.parse(absoluteURL:)).map {
                    usesHTTPS(host: $0.host, port: $0.port)
                } ?? false,
                eventLoopGroup: eventLoopGroup
            ),
            isRepeatable: isRepeatable,
            isHTTPSForm: !isRepeatable && isHTTPSForm(originalEndpoint)
        )

        do {
            var answer = try await fetchFirst(exchange, over: firstRoute(for: exchange))
            try await followRedirects(of: &answer, for: exchange)
            try await fetchWholeIfRewritten(&answer, for: exchange)
            try Task.checkCancellation()
            let transformed = try await transform(answer, for: exchange)

            let byteCount = UInt64(transformed.body.count)
            recordRequest(bytes: byteCount)
            logBuffer.append(
                kind: .httpProxy,
                clientAddress: clientAddress,
                summary: "\(request.method) \(originalEndpoint.absoluteURLString)",
                status: "\(transformed.statusCode) \(transformed.reasonPhrase)",
                bytesTransferred: byteCount,
                isError: transformed.statusCode >= 500
            )
            return transformed
        } catch {
            return answerFailure(error, to: request, for: originalEndpoint, clientAddress: clientAddress)
        }
    }

    /// Where to send a request first.
    private struct Route {
        var endpoint: HTTPTargetEndpoint
        var allowsPlainHTTPFallback = false
        /// Whether HTTPS is tried because of a link, not because the user's settings say so.
        var isLinked = false
    }

    /// Selects the first scheme and destination based on the active mode and what is known about the host.
    private func firstRoute(for exchange: Exchange) -> Route {
        let cfg = exchange.configuration
        let originalEndpoint = exchange.originalEndpoint
        if cfg.transformMode == .wayback,
           let archiveEP = WaybackURLRewriter.archiveEndpoint(
               for: originalEndpoint,
               datePin: cfg.waybackDate,
               waybackBaseURL: cfg.waybackBaseURL
           ) {
            return Route(endpoint: archiveEP)
        }
        guard originalEndpoint.scheme == "http" else { return Route(endpoint: originalEndpoint) }

        let overHTTPS = originalEndpoint.withScheme("https", port: httpsPort(for: originalEndpoint.port))
        if usesHTTPS(host: originalEndpoint.host, port: originalEndpoint.port) {
            // No plaintext fallback: the host uses HTTPS, so its cookies and
            // passwords must not go out in the clear because someone blocks or fakes port 443.
            return Route(endpoint: overHTTPS)
        }
        let isLinked = exchange.isHTTPSForm || linkedHTTPSAuthorities.contains(
            HTTPSAuthorityKey(host: originalEndpoint.host, port: originalEndpoint.port)
        )
        // A form that a page sends with `https://` is never sent in the clear, also not after a page of the
        // site was fetched that way.
        if isLinked, !isPlainHTTP(originalEndpoint, trustsFailedConnections: !exchange.isHTTPSForm) {
            return Route(endpoint: overHTTPS, allowsPlainHTTPFallback: true, isLinked: true)
        }
        if originalEndpoint.port == limits.httpPort &&
            cfg.upgradeHTTPToHTTPS &&
            !HTTPTargetEndpoint.isLocalOrPrivateHost(originalEndpoint.host),
           !isPlainHTTP(originalEndpoint) {
            // Optimistically try HTTPS on port 443 for public hosts; fall back to plaintext
            // port 80 if no HTTPS connection can be made. Local/private origins (127.0.0.1, 10.0.2.2, 192.168.x.x,
            // localhost, *.local) fetch plain HTTP directly without stalling on port 443 while
            // still running full HTML/CSS/image transformations in `transformResponse`.
            return Route(endpoint: originalEndpoint.withScheme("https", port: limits.httpsPort), allowsPlainHTTPFallback: true)
        }
        return Route(endpoint: originalEndpoint)
    }

    /// Fetches the page from where `route` says, and over plain HTTP if HTTPS does not work and the route allows that.
    private func fetchFirst(_ exchange: Exchange, over route: Route) async throws -> Answer {
        let originalEndpoint = exchange.originalEndpoint
        do {
            let response = try await exchange.origin.fetch(
                exchange.request, from: route.endpoint, stripCredentials: exchange.stripsCredentials
            )
            if route.allowsPlainHTTPFallback,
               (200..<300).contains(response.statusCode) || Self.setsCookieOverHTTPS(response, from: route.endpoint) {
                // It works over HTTPS, so from now on it must.
                rememberHTTPSAuthority(HTTPSAuthorityKey(host: originalEndpoint.host, port: originalEndpoint.port))
            }
            return Answer(response: response, endpoint: route.endpoint, strippedCredentials: exchange.stripsCredentials, request: exchange.request)
        } catch {
            try Task.checkCancellation()
            // Without a connection or a TLS session nothing was sent, so any request may be tried again. But a form
            // that a page sends with `https://` must not go out in the clear, and no form of a site that was linked
            // with `https://` because of a certificate that someone may have faked.
            guard route.allowsPlainHTTPFallback, let failure = Self.httpsSetupFailure(error),
                  exchange.isRepeatable || (failure == .connection && !exchange.isHTTPSForm)
                    || (failure == .handshake && !route.isLinked) else { throw error }
            // The client asked for plain HTTP, and many old sites answer on port 443
            // with a certificate for another name. But a bad certificate may also
            // come from an attacker, and so may a closed or reset connection, so send
            // nothing that identifies the user.
            let strippedCredentials = exchange.stripsCredentials || failure != .connection
            let response: HTTPResponse
            do {
                response = try await exchange.origin.fetch(
                    exchange.request, from: originalEndpoint, stripCredentials: strippedCredentials
                )
            } catch let plainError {
                // The link was to HTTPS, so its error is the one that helps.
                throw route.isLinked ? error : plainError
            }
            if failure == .connection { rememberPlainHTTP(Self.plainKey(of: originalEndpoint)) }
            return Answer(response: response, endpoint: originalEndpoint, strippedCredentials: strippedCredentials, request: exchange.request)
        }
    }

    /// Follows same-URL HTTP->HTTPS upgrade redirects (RFC 9110 §15.4) and Wayback
    /// archive snapshot redirects internally (max 4 hops) so rewriting Location back
    /// to `http://` never traps a Classic browser in an infinite redirect loop.
    private func followRedirects(of answer: inout Answer, for exchange: Exchange) async throws {
        let originalEndpoint = exchange.originalEndpoint
        var hops = 0
        // The browser never sees the answers in between, but has to get their cookies.
        var earlierCookies: [(name: String, value: String)] = []
        defer { answer.response.headers.insert(contentsOf: earlierCookies, at: 0) }
        while exchange.isRepeatable && hops < 4 &&
              [301, 302, 303, 307, 308].contains(answer.response.statusCode),
              let rawLocation = answer.response.headerValue(named: "Location"),
              let redirect = Self.resolveRedirectLocation(rawLocation, relativeTo: answer.endpoint) {
            let current = answer.endpoint
            let isSameHost = redirect.host.lowercased() == current.host.lowercased()
            let isSameHostHTTPSUpgrade = current.scheme == "http" && redirect.scheme == "https" &&
                isSameHost && redirect.pathAndQuery == current.pathAndQuery
            let isWaybackRedirect = exchange.configuration.transformMode == .wayback &&
                isSameHost && redirect.pathAndQuery.hasPrefix("/web/")

            // The archived page itself redirected to another address. The browser has to know that,
            // or it resolves the relative links of the new page against the old address
            // (RFC 3986 section 5.1.3).
            if isWaybackRedirect {
                let archived = WaybackURLRewriter.unwrapWaybackURL(redirect.pathAndQuery)
                if !archived.hasPrefix("/"),
                   !Self.isSameArchivedPage(archived, as: originalEndpoint.absoluteURLString) {
                    // Requests have no fragment, so the endpoint lost it (RFC 9110 section 10.2.2).
                    let fragment = archived.contains("#") ? "" : rawLocation.drop { $0 != "#" }
                    answer.response.setHeader("Location", value: archived + fragment)
                    break
                }
            }

            // Asked over HTTPS on our own initiative, the site sends the client back to the HTTP address it
            // started from. Passing that on would send the browser in circles.
            let isReturnToHTTP = Self.isReturnToHTTP(redirect, original: originalEndpoint, current: current)

            guard isSameHostHTTPSUpgrade || isWaybackRedirect || isReturnToHTTP else {
                if redirect.scheme == "https" {
                    let downgradedPort: UInt16 = redirect.port == 443 ? 80 : redirect.port
                    rememberHTTPSLink(to: HTTPSAuthorityKey(host: redirect.host, port: downgradedPort))
                }
                break
            }
            if isReturnToHTTP { rememberPlainHTTP(originalEndpoint.absoluteURLString) }
            if !exchange.stripsCredentials {
                let cookies = answer.response.headers.filter {
                    $0.name.lowercased() == "set-cookie" && current.maySetCookie($0.value)
                }
                earlierCookies += cookies
                answer.request.takeCookies(cookies.map(\.value), from: current)
            }
            answer.endpoint = redirect
            // Cookies and passwords of a host known to use HTTPS never go out in the clear.
            let mustStrip = isReturnToHTTP && usesHTTPS(host: originalEndpoint.host, port: originalEndpoint.port)
            answer.strippedCredentials = exchange.stripsCredentials || mustStrip
            answer.response = try await exchange.origin.fetch(
                answer.request, from: redirect, stripCredentials: answer.strippedCredentials
            )
            if isSameHostHTTPSUpgrade {
                // A redirect to another port says nothing about the other pages of the site: a router may move
                // only `/admin` to :8443. Each of them is asked for again where the browser asked.
                if redirect.port == httpsPort(for: current.port) {
                    rememberHTTPSAuthority(HTTPSAuthorityKey(host: redirect.host, port: current.port))
                }
                if redirect.port != 443 {
                    rememberHTTPSAuthority(HTTPSAuthorityKey(host: redirect.host, port: redirect.port))
                }
            }
            hops += 1
        }

        // Old browsers don't know these codes: 307 came with HTTP/1.1, and RFC 7538 §4 warns that older clients take
        // the 308 of 2014 for a 300. For a page, 302 and 301 mean the same.
        answer.response = answer.response.withRedirectForOldBrowsers(isRepeatable: exchange.isRepeatable)

        // 307 and 308 tell the browser to repeat a request such as a form's POST unchanged (RFC 9110 §15.4.8 and
        // §15.4.9). The proxy leaves that to the browser, but must then let the repeat go to HTTP.
        if !exchange.isRepeatable, [307, 308].contains(answer.response.statusCode),
           let location = answer.response.headerValue(named: "Location"),
           let redirect = Self.resolveRedirectLocation(location, relativeTo: answer.endpoint),
           Self.isReturnToHTTP(redirect, original: originalEndpoint, current: answer.endpoint) {
            rememberPlainHTTP(originalEndpoint.absoluteURLString)
        }
    }

    /// Fetches the whole page when the answer is a part of one that the proxy rewrites or unpacks.
    ///
    /// The browser resumes an interrupted page, but its offset counts bytes of the rewritten page, and a part
    /// cannot be rewritten by itself. Answer with the whole page, as a server without range support does
    /// (RFC 9110 §14.2). Downloads, which are not rewritten, still resume, unless the server compresses them without
    /// being asked to: then its offsets count compressed bytes.
    private func fetchWholeIfRewritten(_ answer: inout Answer, for exchange: Exchange) async throws {
        guard await isPartOfRewrittenPage(answer, for: exchange) else { return }
        var wholePageRequest = answer.request
        wholePageRequest.headers.removeAll { ["range", "if-range"].contains($0.name.lowercased()) }
        var whole = try await exchange.origin.fetch(
            wholePageRequest, from: answer.endpoint, stripCredentials: answer.strippedCredentials
        )
        // Those of answers before this one, and its own.
        whole.headers.insert(contentsOf: answer.response.headers.filter { $0.name.lowercased() == "set-cookie" }, at: 0)
        answer.response = whole
    }

    private func isPartOfRewrittenPage(_ answer: Answer, for exchange: Exchange) async -> Bool {
        let cfg = exchange.configuration
        let response = answer.response
        let pathAndQuery = exchange.originalEndpoint.pathAndQuery
        guard exchange.request.method == "GET", [206, 416].contains(response.statusCode) else { return false }
        if response.statusCode == 206, Self.rewriting(of: response, pathAndQuery: pathAndQuery, configuration: cfg) != nil {
            return true
        }
        if response.statusCode == 206, let encoding = response.headerValue(named: "Content-Encoding"),
           !HTTPDecompressor.encodings(in: encoding).isEmpty, !HTTPDecompressor.passesOn(encoding) {
            return true
        }
        let partType = response.headerValue(named: "Content-Type")
        guard response.statusCode == 416 || !Self.namesMediaType(partType)
            || (cfg.transformMode == .retro && cfg.transcodeModernImages
                && RetroImageTranscoder.isPlatformTranscodingAvailable
                && RetroImageTranscoder.isJPEG(contentType: partType)) else { return false }
        // Without a type the first bytes tell what the file is, and this part may not have them. An
        // error (416) says nothing about the file: the original may just be shorter than the page.
        // Only the start of a photo tells whether it is turned. That stands in a segment of up to 64 KB,
        // usually the first or second one.
        var startRequest = answer.request
        startRequest.headers.removeAll { ["range", "if-range"].contains($0.name.lowercased()) }
        startRequest.headers.append((name: "Range", value: "bytes=0-131071"))
        // If it can't be read, the browser gets the part it asked for.
        guard let start = try? await exchange.origin.fetch(
            startRequest, from: answer.endpoint, stripCredentials: answer.strippedCredentials
        ), (200..<300).contains(start.statusCode) else { return false }
        // If the turn stands even later, the whole photo is always right, a part may not be.
        return Self.rewriting(of: start, pathAndQuery: pathAndQuery, configuration: cfg) != nil
            || Self.mayBeTurnedPhoto(start, pathAndQuery: pathAndQuery, configuration: cfg)
    }

    /// Makes the page readable for an old browser, and remembers which hosts it links to with HTTPS.
    private func transform(_ answer: Answer, for exchange: Exchange) async throws -> HTTPResponse {
        let originalEndpoint = exchange.originalEndpoint
        let (transformed, discoveredHTTPSAuthorities) = try await Self.transformOffActor(
            answer.response,
            originalEndpoint: originalEndpoint,
            clientHTTPVersion: exchange.request.version,
            isHeadRequest: exchange.request.method == "HEAD",
            configuration: exchange.configuration,
            limit: limits.conversion
        )
        for authority in discoveredHTTPSAuthorities { rememberHTTPSLink(to: authority) }
        // The relative addresses of a page that came over HTTPS mean HTTPS too. That matters for an error page with
        // a form, such as a refused login, which does not count as proof that the host uses HTTPS.
        if exchange.configuration.transformMode != .wayback,
           answer.endpoint.scheme == "https", originalEndpoint.scheme == "http",
           !usesHTTPS(host: originalEndpoint.host, port: originalEndpoint.port),
           transformed.body.range(of: Data("<form".utf8)) != nil {
            rememberHTTPSLink(to: HTTPSAuthorityKey(formAt: originalEndpoint).withAnyForm)
        }
        return transformed
    }

    /// Records a failed request and returns the error page for it.
    private func answerFailure(
        _ error: any Error, to request: HTTPRequest, for originalEndpoint: HTTPTargetEndpoint, clientAddress: String
    ) -> HTTPResponse {
        if Task.isCancelled {
            // The browser closed the connection, so nobody reads an answer.
            let message = "The browser closed the connection."
            logBuffer.append(
                kind: .httpProxy,
                clientAddress: clientAddress,
                summary: "\(request.method) \(originalEndpoint.absoluteURLString)",
                status: "Canceled by the browser"
            )
            return .plainError(statusCode: 502, title: "Bad Gateway", message: message, clientHTTPVersion: request.version)
        }
        // Map upstream timeouts to 504 Gateway Timeout (RFC 9110 §15.6.5) and transport,
        // TLS, or upstream decompression errors to 502 Bad Gateway (RFC 9110 §15.6.3).
        let statusCode: Int
        let title: String
        switch error as? RetroProxyServerError {
        case .destinationIsProxy:
            return answerLocally(Self.statusPage(clientHTTPVersion: request.version), to: request, clientAddress: clientAddress)
        case .destinationNotAllowed:
            (statusCode, title) = (403, "Forbidden")
        case .upstreamTimeout:
            (statusCode, title) = (504, "Gateway Timeout")
        default:
            (statusCode, title) = (502, "Bad Gateway")
        }
        let errResp = HTTPResponse.plainError(
            statusCode: statusCode,
            title: title,
            message: "Could not fetch \(originalEndpoint.absoluteURLString): \(error.localizedDescription)",
            clientHTTPVersion: request.version
        )
        recordRequest(bytes: UInt64(errResp.body.count))
        logBuffer.append(
            kind: .httpProxy,
            clientAddress: clientAddress,
            summary: "\(request.method) \(originalEndpoint.absoluteURLString)",
            status: "\(statusCode) \(title)",
            bytesTransferred: UInt64(errResp.body.count),
            isError: true
        )
        return errResp
    }

    /// Records and returns a response the proxy makes itself.
    private func answerLocally(_ response: HTTPResponse, to request: HTTPRequest, clientAddress: String) -> HTTPResponse {
        recordRequest(bytes: UInt64(response.body.count))
        logBuffer.append(
            kind: .httpProxy,
            clientAddress: clientAddress,
            summary: "\(request.method) \(request.target)",
            status: "\(response.statusCode) \(response.reasonPhrase)",
            bytesTransferred: UInt64(response.body.count),
            isError: response.statusCode >= 400
        )
        return response
    }

    /// Page shown to a browser that opens the proxy's own address.
    private static func statusPage(clientHTTPVersion: String) -> HTTPResponse {
        let html = """
        <html><head><title>AfterTalk Retro Proxy</title></head><body bgcolor="#FFFFFF" text="#000000">
        <h2>AfterTalk Retro Proxy</h2>
        <p>The proxy is running. To use it, enter this address and port as the HTTP proxy in your browser's settings.</p>
        </body></html>
        """
        return HTTPResponse(
            version: clientHTTPVersion,
            statusCode: 200,
            headers: [("Content-Type", "text/html; charset=iso-8859-1")],
            body: Data(html.utf8)
        )
    }

    /// Whether a site gave the browser a cookie over HTTPS and does not send it back to HTTP. A site answers a log-in
    /// this way, with a redirect, and the cookie is then as good as the password.
    private static func setsCookieOverHTTPS(_ response: HTTPResponse, from endpoint: HTTPTargetEndpoint) -> Bool {
        guard response.headerValue(named: "Set-Cookie") != nil else { return false }
        guard let location = response.headerValue(named: "Location") else { return true }
        return resolveRedirectLocation(location, relativeTo: endpoint)?.scheme == "https"
    }

    /// Why no HTTPS connection could be set up.
    private enum HTTPSSetupFailure {
        /// No connection was made, so nothing was sent.
        case connection
        /// The server closed the connection without an answer, perhaps after reading the request.
        case closed
        /// The server's certificate or its versions of TLS were refused. The request waits for the end of the handshake,
        /// so nothing was sent.
        case handshake
        /// Another TLS error, perhaps after the request was sent.
        case tls
    }

    /// Classifies errors from before the origin could act on the request. Others, such as a
    /// timeout, give `nil`.
    private static func httpsSetupFailure(_ error: any Error) -> HTTPSSetupFailure? {
        if case RetroProxyServerError.upstreamConnectionFailed = error { return .connection }
        if case RetroProxyServerError.upstreamClosed = error { return .closed }
        // Firewalls and load balancers without a site on port 443 often reset the connection.
        if let error = error as? IOError, [ECONNRESET, EPIPE].contains(error.errnoCode) { return .closed }
        if error is NIOSSLExtraError { return .handshake } // The certificate is for another name
        if case NIOSSLError.handshakeFailed = error { return .handshake }
        return error is NIOSSLError || error is BoringSSLError ? .tls : nil
    }

    // MARK: - Response Transformation

    /// Threads for ``transformResponse(_:originalEndpoint:clientHTTPVersion:isHeadRequest:configuration:onDowngradedAuthority:)``,
    /// which can take seconds for a large page and must hold up neither the actor nor Swift's
    /// cooperative thread pool.
    private static let transformQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.codebutler.aftertalk.retroproxy.transform"
        queue.maxConcurrentOperationCount = max(2, System.coreCount / 2)
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private static func transformOffActor(
        _ upstream: HTTPResponse,
        originalEndpoint: HTTPTargetEndpoint,
        clientHTTPVersion: String,
        isHeadRequest: Bool,
        configuration: RetroHTTPProxyConfiguration,
        limit: Duration
    ) async throws -> (HTTPResponse, [HTTPSAuthorityKey]) {
        // All clients share the few threads, so no response may keep one for long, and none at all when its
        // browser has gone.
        let work = WorkLimit(limit)
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    transformQueue.addOperation {
                        continuation.resume(with: Result {
                            try work.run {
                                var authorities: [HTTPSAuthorityKey] = []
                                let response = try transformResponse(
                                    upstream,
                                    originalEndpoint: originalEndpoint,
                                    clientHTTPVersion: clientHTTPVersion,
                                    isHeadRequest: isHeadRequest,
                                    configuration: configuration,
                                    onDowngradedAuthority: { authorities.append($0) }
                                )
                                return (response, authorities)
                            }
                        })
                    }
                }
            } onCancel: {
                work.cancel()
            }
        } catch is WorkLimit.Stopped {
            throw RetroProxyServerError.conversionTooLong
        }
    }

    /// Largest HTML or CSS document rewritten. Parsing takes many times its size in memory, and
    /// no Classic Mac browser could show a larger one.
    static let maxTextDocumentBytes = 8 * 1024 * 1024

    /// Applies decompression, header rewriting, DOM-based HTML/CSS transformation with
    /// strict charset agreement, and optional image transcoding to an upstream ``HTTPResponse``.
    ///
    /// Throws ``HTTPDecompressionError`` if the upstream body declared a `Content-Encoding`
    /// that fails decompression or exceeds the safety limit (so callers return `502 Bad Gateway`
    /// rather than serving corrupted compressed bytes with `Content-Encoding` stripped).
    public static func transformResponse(
        _ upstream: HTTPResponse,
        originalEndpoint: HTTPTargetEndpoint,
        clientHTTPVersion: String,
        isHeadRequest: Bool,
        configuration: RetroHTTPProxyConfiguration,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) throws -> HTTPResponse {
        var response = upstream
        response.version = clientHTTPVersion

        // 1. Inflate gzip/deflate bodies (RFC 9110 §8.4). Propagate decompression failures so
        //    we return 502 Bad Gateway instead of forwarding corrupt compressed bytes.
        let encoding = response.headerValue(named: "Content-Encoding")
        let passesOn = encoding.map(HTTPDecompressor.passesOn) ?? false
        if !isHeadRequest, let encoding, !passesOn, !response.body.isEmpty {
            let decompressed = try HTTPDecompressor.decompress(
                response.body,
                contentEncoding: encoding,
                maxOutputBytes: max(configuration.maxBodyBytes * 2, HTTPDecompressor.defaultMaxOutputBytes)
            )
            response.body = decompressed
            response.removeHeader("Content-Encoding")
        }

        // 2. Rewrite Location redirects (RFC 9110 §10.2.2) and strip Secure/SameSite cookies (RFC 6265).
        response.headers = HTMLRewriter.rewriteResponseHeaders(
            response.headers,
            mode: configuration.transformMode,
            onDowngradedAuthority: onDowngradedAuthority
        )

        // 3. Transform payload by MIME media type (RFC 9110 §8.3.1) and active proxy mode.
        //    Applies uniformly to BOTH HTTPS-bridged and plain-HTTP origins (including
        //    local/private IPs such as 10.0.2.2 and 127.0.0.1 on non-standard ports),
        //    and sniffs magic bytes when an origin omits Content-Type or uses a generic
        //    `application/octet-stream` type.
        //    A part of a file (206) stays as it is: only a whole document can be parsed.
        if !isHeadRequest, response.statusCode != 206, !passesOn,
           let (kind, effectiveCT, mediaType) = rewriting(
               of: response, pathAndQuery: originalEndpoint.pathAndQuery, configuration: configuration
           ) {
            if kind != .image && response.body.count > maxTextDocumentBytes {
                throw HTTPParseError.bodyTooLarge
            }

            switch kind {
            case .html:
                let (decoded, formCharset) = HTMLTextDecoder.decodeDocument(response.body, contentType: effectiveCT)
                let rewritten: String
                switch configuration.transformMode {
                case .passthrough:
                    rewritten = HTMLRewriter.rewriteHTMLForTLSDowngrade(
                        decoded,
                        unwrapWayback: false,
                        normalizeCharsetToUTF8: true,
                        formCharset: formCharset,
                        onDowngradedAuthority: onDowngradedAuthority
                    )
                    // Keep HTTP Content-Type charset in strict agreement with emitted UTF-8 bytes.
                    response.setHeader("Content-Type", value: "\(mediaType); charset=utf-8")
                case .wayback:
                    rewritten = HTMLRewriter.rewriteHTMLForTLSDowngrade(
                        decoded,
                        unwrapWayback: true,
                        normalizeCharsetToUTF8: true,
                        formCharset: formCharset,
                        onDowngradedAuthority: onDowngradedAuthority
                    )
                    response.setHeader("Content-Type", value: "\(mediaType); charset=utf-8")
                case .retro:
                    // Retro HTML encodes all non-ASCII scalars as `&#...;` numeric references
                    // so emitted bytes strictly conform to `charset=iso-8859-1`.
                    rewritten = HTMLRewriter.simplifyHTMLForRetroBrowser(
                        decoded,
                        pageURL: originalEndpoint.absoluteURLString,
                        formCharset: formCharset,
                        onDowngradedAuthority: onDowngradedAuthority
                    )
                    response.setHeader("Content-Type", value: "text/html; charset=iso-8859-1")
                }
                response.body = Data(rewritten.utf8)
                // Offsets into the original file mean nothing in the rewritten one.
                response.setHeader("Accept-Ranges", value: "none")
            case .css:
                let decoded = HTMLTextDecoder.decode(response.body, contentType: effectiveCT)
                let rewritten = HTMLRewriter.rewriteCSSForTLSDowngrade(
                    decoded,
                    unwrapWayback: configuration.transformMode == .wayback,
                    normalizeCharsetToUTF8: true,
                    onDowngradedAuthority: onDowngradedAuthority
                )
                response.setHeader("Content-Type", value: "text/css; charset=utf-8")
                response.body = Data(rewritten.utf8)
                response.setHeader("Accept-Ranges", value: "none")
            case .image:
                let transcoded = RetroImageTranscoder.transcodeIfNeeded(
                    data: response.body,
                    contentType: effectiveCT,
                    maxWidth: configuration.maxImageWidth
                )
                if transcoded.wasTranscoded {
                    response.body = transcoded.data
                    response.setHeader("Content-Type", value: transcoded.contentType)
                    response.setHeader("Accept-Ranges", value: "none")
                }
            }
        }

        return response
    }

    /// The documents that the proxy changes on the way to the browser.
    private enum Rewriting {
        case html, css, image
    }

    /// How `response` is rewritten, with its content type and the media type in it, or `nil` if the proxy passes
    /// its body on unchanged.
    private static func rewriting(
        of response: HTTPResponse, pathAndQuery: String, configuration: RetroHTTPProxyConfiguration
    ) -> (kind: Rewriting, contentType: String, mediaType: String)? {
        guard !response.body.isEmpty, let contentType = effectiveContentType(
            declared: response.headerValue(named: "Content-Type"), body: response.body, pathAndQuery: pathAndQuery
        ) else { return nil }
        let mediaType = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if mediaType == "text/html" || mediaType == "application/xhtml+xml" { return (.html, contentType, mediaType) }
        if mediaType == "text/css" { return (.css, contentType, mediaType) }
        if configuration.transformMode == .retro, configuration.transcodeModernImages,
           RetroImageTranscoder.shouldTranscode(contentType: contentType)
            || RetroImageTranscoder.isTurnedPhoto(contentType: contentType, data: response.body) {
            return (.image, contentType, mediaType)
        }
        return nil
    }

    /// Whether `start`, the first part of a file, is a JPEG that ends before it is clear whether the photo is turned.
    private static func mayBeTurnedPhoto(
        _ start: HTTPResponse, pathAndQuery: String, configuration: RetroHTTPProxyConfiguration
    ) -> Bool {
        configuration.transformMode == .retro && configuration.transcodeModernImages
            && RetroImageTranscoder.isPlatformTranscodingAvailable
            && RetroImageTranscoder.isJPEG(contentType: effectiveContentType(
                declared: start.headerValue(named: "Content-Type"), body: start.body, pathAndQuery: pathAndQuery
            ))
            && JPEGFrame.orientation(of: start.body) == nil
    }

    /// Whether a `Content-Type` tells what a file is. `application/octet-stream` says only that it has bytes, and
    /// `multipart/byteranges` that the answer has several parts of it (RFC 9110 §14.6).
    private static func namesMediaType(_ contentType: String?) -> Bool {
        let mediaType = (contentType ?? "")
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return !["", "application/octet-stream", "binary/octet-stream", "multipart/byteranges"].contains(mediaType)
    }

    /// Resolves the effective MIME `Content-Type` for transformation, honoring explicit
    /// origin declarations while falling back to WHATWG MIME Sniffing §6 magic-byte
    /// detection (PNG, WebP, AVIF, HEIC, SVG, JPEG, HTML) when an origin omits `Content-Type`
    /// or returns generic `application/octet-stream`.
    private static func effectiveContentType(
        declared: String?,
        body: Data,
        pathAndQuery: String
    ) -> String? {
        if namesMediaType(declared) { return declared }

        if let sniffedImage = RetroImageTranscoder.sniffModernImageContentType(
            data: body,
            pathAndQuery: pathAndQuery
        ) {
            return sniffedImage
        }
        // The JPEG signature (WHATWG MIME Sniffing §6.1)
        if body.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }

        // Sniff HTML documents lacking Content-Type (WHATWG MIME Sniffing §7.1).
        let head = String(decoding: body.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if head.hasPrefix("<!doctype html") ||
           head.hasPrefix("<html") ||
           head.hasPrefix("<head") ||
           head.hasPrefix("<body") {
            return "text/html"
        }

        return declared
    }

    /// Whether two URLs name the same page in the Wayback Machine, which ignores scheme, default
    /// port, letter case and a leading `www.` when it looks for a snapshot.
    private static func isSameArchivedPage(_ first: String, as second: String) -> Bool {
        func key(_ url: String) -> String? {
            guard let endpoint = HTTPTargetEndpoint.parse(absoluteURL: WaybackURLRewriter.unwrapWaybackURL(url)) else { return nil }
            let host = endpoint.host.lowercased()
            let port = endpoint.port == 443 ? 80 : endpoint.port
            return "\(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host):\(port)\(endpoint.pathAndQuery.lowercased())"
        }
        guard let first = key(first), let second = key(second) else { return false }
        return first == second
    }

    /// Resolves an absolute, protocol-relative (`//host/...`), or root-relative `Location`
    /// header reference against `base` per RFC 3986 §5.2.
    static func resolveRedirectLocation(
        _ location: String,
        relativeTo base: HTTPTargetEndpoint
    ) -> HTTPTargetEndpoint? {
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let abs = HTTPTargetEndpoint.parse(absoluteURL: trimmed) {
            return abs
        }
        if trimmed.hasPrefix("//") {
            return HTTPTargetEndpoint.parse(absoluteURL: "\(base.scheme):\(trimmed)")
        }
        if trimmed.hasPrefix("/") {
            return HTTPTargetEndpoint(scheme: base.scheme, host: base.host, port: base.port, pathAndQuery: trimmed)
        }
        return HTTPTargetEndpoint(scheme: base.scheme, host: base.host, port: base.port, pathAndQuery: "/\(trimmed)")
    }

    // MARK: - Upstream SwiftNIO + NIOSSL HTTP/HTTPS Fetcher

    /// Longest time for one complete exchange with an origin, however steadily it sends.
    private static let maxExchangeTime = TimeAmount.minutes(15)

    /// Connects to `endpoint` via SwiftNIO `ClientBootstrap` (attaching `NIOSSLClientHandler`
    /// with RFC 6066 SNI when `endpoint.scheme == "https"`), sends an HTTP/1.1 origin-form
    /// request, and collects the complete ``HTTPResponse`` using ``IncrementalHTTPResponseParser``.
    /// Cancelling the task closes the connection.
    private static func fetchUpstream(
        request: HTTPRequest,
        endpoint: HTTPTargetEndpoint,
        access: UpstreamAccess,
        via: String,
        allowInsecureTLS: Bool,
        stripCredentials: Bool,
        acceptEncoding: String,
        timeoutSeconds: Int,
        maxBodyBytes: Int,
        eventLoopGroup: any EventLoopGroup
    ) async throws -> HTTPResponse {
        let isHTTPS = (endpoint.scheme == "https")
        let sslContext: NIOSSLContext?
        if isHTTPS {
            var tlsConfig = TLSConfiguration.makeHybridClientConfiguration()
            if allowInsecureTLS {
                tlsConfig.certificateVerification = .none
            }
            sslContext = try NIOSSLContext(configuration: tlsConfig)
        } else {
            sslContext = nil
        }

        let eventLoop = eventLoopGroup.next()
        let responsePromise = eventLoop.makePromise(of: HTTPResponse.self)
        let resolver = PermittedAddressResolver(access: access, eventLoop: eventLoop)
        let requestBytes = request.serializeUpstreamRequest(
            endpoint: endpoint,
            acceptEncoding: acceptEncoding,
            stripCredentials: stripCredentials,
            via: via
        )
        let isHead = (request.method.uppercased() == "HEAD")
        // RFC 6066 §3 forbids IP address literals in the TLS SNI extension.
        let sniHost = RetroTLSBridgeServer.sniHostname(for: endpoint.host)

        let attempts = CancellableConnect()
        let bootstrap = ClientBootstrap(group: eventLoop)
            .resolver(resolver)
            .connectTimeout(.seconds(Int64(max(1, timeoutSeconds))))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try attempts.add(channel)
                    if let sslContext {
                        let sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHost
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    // An origin that keeps sending may take long; one that stops does not get to.
                    try channel.pipeline.syncOperations.addHandler(
                        IdleStateHandler(allTimeout: .seconds(Int64(max(5, timeoutSeconds * 2))))
                    )
                    try channel.pipeline.syncOperations.addHandler(
                        UpstreamHTTPResponseHandler(
                            requestBytes: requestBytes,
                            access: access,
                            isHeadRequest: isHead,
                            maxBodyBytes: maxBodyBytes,
                            promise: responsePromise
                        )
                    )
                }
            }

        try Task.checkCancellation()
        let channel: any Channel
        do {
            channel = try await attempts.wait(for: bootstrap.connect(host: endpoint.host, port: Int(endpoint.port)))
        } catch {
            responsePromise.fail(error)
            if let refusal = resolver.refusal { throw refusal.error(host: endpoint.host) }
            throw RetroProxyServerError.upstreamConnectionFailed("\(endpoint.host):\(endpoint.port) — \(error.localizedDescription)")
        }

        // Origins that trickle bytes forever are cut off as well, but only long after a slow
        // large download has had time to finish.
        let timeoutTask = channel.eventLoop.scheduleTask(in: Self.maxExchangeTime) {
            responsePromise.fail(RetroProxyServerError.upstreamTimeout)
            channel.close(promise: nil)
        }

        defer {
            timeoutTask.cancel()
            channel.close(promise: nil)
        }

        return try await withTaskCancellationHandler {
            try await responsePromise.futureResult.get()
        } onCancel: {
            responsePromise.fail(CancellationError())
            channel.close(promise: nil)
        }
    }
}

/// Lets a cancelled task stop a connection that is still being set up. Waiting for NIO's future does
/// not notice the cancellation, and a server that does not answer would hold the task until the
/// connection times out.
private final class CancellableConnect: Sendable {
    private struct State {
        var isCancelled = false
        var channels: [any Channel] = []
    }

    private let state = Mutex(State())

    /// Call this from the channel initializer. NIO tries several addresses of one name, each on its
    /// own channel (RFC 8305), and a cancelled task starts no further one.
    func add(_ channel: any Channel) throws {
        try state.withLock {
            guard !$0.isCancelled else { throw CancellationError() }
            $0.channels.append(channel)
        }
    }

    func wait(for connection: EventLoopFuture<any Channel>) async throws -> any Channel {
        try await withTaskCancellationHandler {
            try await connection.get()
        } onCancel: {
            let channels = state.withLock {
                $0.isCancelled = true
                return $0.channels
            }
            for channel in channels { channel.close(promise: nil) }
        }
    }
}

// MARK: - Client Connection Channel Handler

extension UpstreamAccess.Refusal {
    func error(host: String) -> RetroProxyServerError {
        switch self {
        case .proxyItself: return .destinationIsProxy
        case .localAddress: return .destinationNotAllowed(host)
        }
    }
}

/// Reads the requests of one browser and answers them.
///
/// A `CONNECT` request (RFC 9110 §9.3.6) becomes a plain tunnel, all others go to
/// ``RetroHTTPProxyServer/processRequest(_:clientAddress:eventLoopGroup:)``.
///
/// All state is confined to the client channel's event loop.
///
/// `@unchecked` because SwiftNIO calls it, and it changes its variables, only on the event loop of its channel.
private final class HTTPProxyClientHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    /// Responses are written in pieces of this size, so that a slow link shows progress to the
    /// idle timer.
    private static let writeSliceBytes = 32 * 1024

    private enum Phase {
        case readingRequest
        /// Working on the request; silence on the connection is normal.
        case processing
        case responding
    }

    private let server: RetroHTTPProxyServer
    private var reader = HTTPRequestReader()
    private var phase = Phase.readingRequest
    private var clientAddressString = "unknown"
    private var requestTask: Task<Void, Never>?

    init(server: RetroHTTPProxyServer) {
        self.server = server
    }

    func channelActive(context: ChannelHandlerContext) {
        if let remote = context.channel.remoteAddress {
            clientAddressString = remote.ipAddress ?? remote.description
        }
        let srv = server
        guard srv.connectionLimiter.acquire() else {
            respond(statusCode: 503, title: "Service Unavailable", message: "The proxy has too many open connections.", channel: context.channel)
            return
        }
        Task { await srv.incrementActiveConnections() }
        // Bind decrement directly to `channel.closeFuture` so `activeConnections` ALWAYS
        // decrements exactly once even after this handler is removed during CONNECT handoff.
        context.channel.closeFuture.whenComplete { _ in
            // Nobody waits for the answer any more. The connection counts until the work for it has ended.
            let work = self.requestTask
            work?.cancel()
            Task {
                await work?.value
                srv.connectionLimiter.release()
                await srv.decrementActiveConnections()
            }
        }
        // Refuse a client from elsewhere now, without reading its request first.
        let channel = context.channel
        guard let remote = channel.remoteAddress, !ProxyAddressRules.isLocalClient(remote) else { return }
        Task {
            guard await !srv.configuration.allowPublicClients else { return }
            channel.eventLoop.execute {
                guard self.phase == .readingRequest else { return }
                self.refuseForeignClient(channel: channel)
            }
        }
    }

    private func refuseForeignClient(summary: String = "Connection", version: String = "HTTP/1.0", channel: any Channel) {
        refuse(
            "The proxy serves only computers on its own network.",
            logStatus: "403 Client not on a local network",
            summary: summary, clientHTTPVersion: version, clientAddress: clientAddressString, channel: channel
        )
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = Data(unwrapInboundIn(data).readableBytesView)
        guard phase == .readingRequest else {
            // Bytes after a CONNECT request already belong to the tunnel.
            if phase == .processing, reader.buffer.count < HTTPWireParser.maxHeaderBytes {
                reader.appendTrailing(bytes)
            }
            return
        }
        do {
            guard let request = try reader.feed(bytes) else { return }
            phase = .processing
            let channel = context.channel
            let remote = channel.remoteAddress
            requestTask = Task { await self.handle(request, channel: channel, remote: remote) }
        } catch {
            respond(statusCode: 400, title: "Bad Request", message: error.localizedDescription, channel: context.channel)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is IdleStateHandler.IdleStateEvent {
            if phase != .processing { context.close(promise: nil) }
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        httpProxyLogger.debug("HTTP proxy client error: \(error)")
        context.close(promise: nil)
    }

    private func handle(_ request: HTTPRequest, channel: any Channel, remote: SocketAddress?) async {
        let clientAddress = remote?.ipAddress ?? remote?.description ?? "unknown"
        let configuration = await server.configuration
        if !configuration.allowPublicClients, let remote, !ProxyAddressRules.isLocalClient(remote) {
            refuseForeignClient(summary: "\(request.method) \(request.target)", version: request.version, channel: channel)
        } else if request.method == "CONNECT" {
            await openTunnel(request, configuration: configuration, clientAddress: clientAddress, channel: channel)
        } else {
            let response = await server.processRequest(request, clientAddress: clientAddress, eventLoopGroup: channel.eventLoop)
            send(response, clientHTTPVersion: request.version, omitBody: request.method == "HEAD", channel: channel)
        }
    }

    private func refuse(_ message: String, logStatus: String, summary: String, clientHTTPVersion: String, clientAddress: String, channel: any Channel) {
        server.logBuffer.append(
            kind: .httpProxy,
            clientAddress: clientAddress,
            summary: summary,
            status: logStatus,
            isError: true
        )
        respond(statusCode: 403, title: "Forbidden", message: message, clientHTTPVersion: clientHTTPVersion, channel: channel)
    }

    private func respond(
        statusCode: Int,
        title: String,
        message: String,
        clientHTTPVersion: String = "HTTP/1.0",
        channel: any Channel
    ) {
        let response = HTTPResponse.plainError(
            statusCode: statusCode, title: title, message: message, clientHTTPVersion: clientHTTPVersion
        )
        send(response, clientHTTPVersion: clientHTTPVersion, omitBody: false, channel: channel)
    }

    /// Writes `response` and closes the connection.
    private func send(_ response: HTTPResponse, clientHTTPVersion: String, omitBody: Bool, channel: any Channel) {
        let wire = response.serializeForClassicClient(clientHTTPVersion: clientHTTPVersion, omitBody: omitBody)
        let write: @Sendable () -> Void = {
            self.phase = .responding
            var out = channel.allocator.buffer(capacity: wire.count)
            out.writeBytes(wire)
            while let slice = out.readSlice(length: min(Self.writeSliceBytes, out.readableBytes)), slice.readableBytes > 0 {
                channel.write(slice, promise: nil)
            }
            channel.writeAndFlush(channel.allocator.buffer(capacity: 0)).whenComplete { result in
                guard case .success = result, self.server.lingerLimiter.acquire() else {
                    channel.close(promise: nil)
                    return
                }
                // RFC 9112 §9.6: closing while request bytes are unread makes TCP reset the
                // connection, and the client may lose this response. Close only our side, discard
                // what still arrives, and close fully when the client does or the time is up.
                let deadline = channel.eventLoop.scheduleTask(in: self.server.limits.lingeringClose) {
                    channel.close(promise: nil)
                }
                channel.closeFuture.whenComplete { _ in
                    deadline.cancel()
                    self.server.lingerLimiter.release()
                }
                channel.close(mode: .output).whenFailure { _ in channel.close(promise: nil) }
            }
        }
        if channel.eventLoop.inEventLoop {
            write()
        } else {
            channel.eventLoop.execute(write)
        }
    }

    // MARK: CONNECT

    /// Establishes a transparent RFC 9110 §9.3.6 `HTTP CONNECT` TCP tunnel for browsers
    /// (such as Classilla) that explicitly request end-to-end tunneling.
    private func openTunnel(
        _ request: HTTPRequest,
        configuration: RetroHTTPProxyConfiguration,
        clientAddress: String,
        channel: any Channel
    ) async {
        guard let endpoint = try? request.resolvedEndpoint() else {
            respond(statusCode: 400, title: "Bad Request", message: "Invalid CONNECT target", clientHTTPVersion: request.version, channel: channel)
            return
        }
        guard configuration.allowedConnectPorts.contains(endpoint.port) else {
            refuse(
                "The proxy does not open tunnels to port \(endpoint.port).",
                logStatus: "403 Port not allowed",
                summary: "\(request.method) \(request.target)", clientHTTPVersion: request.version,
                clientAddress: clientAddress, channel: channel
            )
            return
        }
        let access = UpstreamAccess(
            allowLocalDestinations: configuration.allowLocalDestinations,
            proxyPort: await server.stats().boundPort
        )
        let resolver = PermittedAddressResolver(access: access, eventLoop: channel.eventLoop)
        // The upstream channel reads nothing until its relay is in place. It shares the client's
        // event loop, so the hand-over below is a single step on that loop.
        let attempts = CancellableConnect()
        let bootstrap = ClientBootstrap(group: channel.eventLoop)
            .resolver(resolver)
            .connectTimeout(.seconds(15))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelInitializer { upstream in
                upstream.eventLoop.makeCompletedFuture { try attempts.add(upstream) }
            }

        do {
            let upstream = try await attempts.wait(for: bootstrap.connect(host: endpoint.host, port: Int(endpoint.port)))
            if let refusal = upstream.remoteAddress.flatMap(access.refusal(for:)) {
                upstream.close(promise: nil)
                throw refusal.error(host: endpoint.host)
            }
            do {
                try await channel.eventLoop.submit {
                    try self.startRelay(client: channel, upstream: upstream, httpVersion: request.version)
                }.get()
            } catch {
                upstream.close(promise: nil)
                channel.close(promise: nil)
                return
            }
            server.logBuffer.append(
                kind: .httpProxy,
                clientAddress: clientAddress,
                summary: "CONNECT \(endpoint.host):\(endpoint.port)",
                status: "200 Tunnel",
                bytesTransferred: 0
            )
            await server.recordRequest(bytes: 0)
        } catch {
            // The browser has gone: there is nobody to answer, and nothing went wrong.
            guard !Task.isCancelled else { return }
            let cause = resolver.refusal?.error(host: endpoint.host) ?? error
            if cause is RetroProxyServerError {
                refuse(
                    cause.localizedDescription, logStatus: "403 Destination not allowed",
                    summary: "\(request.method) \(request.target)", clientHTTPVersion: request.version,
                clientAddress: clientAddress, channel: channel
                )
                return
            }
            server.logBuffer.append(
                kind: .httpProxy,
                clientAddress: clientAddress,
                summary: "CONNECT \(endpoint.host):\(endpoint.port)",
                status: "502 Bad Gateway",
                isError: true
            )
            respond(
                statusCode: 502, title: "Bad Gateway", message: "CONNECT failed: \(cause.localizedDescription)",
                clientHTTPVersion: request.version, channel: channel
            )
        }
    }

    /// Replaces this handler with relays in both directions. Runs on the shared event loop.
    private func startRelay(client: any Channel, upstream: any Channel, httpVersion: String) throws {
        guard client.isActive, upstream.isActive else { throw ChannelError.ioOnClosedChannel }
        try upstream.pipeline.syncOperations.addHandler(ProxyByteRelayHandler(peer: client))

        let clientPipeline = client.pipeline.syncOperations
        // This handler stays in place, passing everything on, until its removal completes.
        try clientPipeline.addHandlers([
            IdleStateHandler(allTimeout: server.limits.tunnelIdle),
            ProxyByteRelayHandler(peer: upstream),
        ])
        var ok = client.allocator.buffer(capacity: 64)
        ok.writeString("\(httpVersion) 200 Connection Established\r\n\r\n")
        client.writeAndFlush(ok, promise: nil)
        // What the client sent right behind its request belongs to the tunnel.
        if !reader.buffer.isEmpty {
            var early = upstream.allocator.buffer(capacity: reader.buffer.count)
            early.writeBytes(reader.buffer)
            upstream.writeAndFlush(early, promise: nil)
        }
        clientPipeline.removeHandler(self, promise: nil)
        if let requestTimer = try? clientPipeline.handler(type: IdleStateHandler.self) {
            clientPipeline.removeHandler(requestTimer, promise: nil)
        }
        upstream.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in upstream.close(promise: nil) }
    }
}

// MARK: - Upstream HTTP Response Collector Handler

/// Sends one request to a web server and collects the answer.
///
/// `@unchecked` because SwiftNIO calls it, and it changes its variables, only on the event loop of its channel.
private final class UpstreamHTTPResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let requestBytes: Data
    private let access: UpstreamAccess
    private let promise: EventLoopPromise<HTTPResponse>
    private var parser: IncrementalHTTPResponseParser
    private var completed = false
    private var sentBytes = 0
    private static let sliceBytes = 32 * 1024

    init(
        requestBytes: Data,
        access: UpstreamAccess,
        isHeadRequest: Bool,
        maxBodyBytes: Int,
        promise: EventLoopPromise<HTTPResponse>
    ) {
        self.requestBytes = requestBytes
        self.access = access
        self.promise = promise
        self.parser = IncrementalHTTPResponseParser(
            isHeadResponse: isHeadRequest,
            maxBodyBytes: maxBodyBytes
        )
    }

    func channelActive(context: ChannelHandlerContext) {
        // Last check, on the address actually connected to.
        if let refusal = context.remoteAddress.flatMap(access.refusal(for:)) {
            completed = true
            promise.fail(refusal.error(host: context.remoteAddress?.ipAddress ?? ""))
            context.close(promise: nil)
            return
        }
        sendNextSlice(context.channel)
    }

    /// Sends the request in slices, one after the other. ``IdleStateHandler`` counts a write only when it is complete,
    /// so a large upload in one piece would look idle, and TLS would join slices that are written at once.
    private func sendNextSlice(_ channel: any Channel) {
        guard !completed, sentBytes < requestBytes.count else { return }
        let start = requestBytes.startIndex + sentBytes
        let slice = requestBytes[start..<min(start + Self.sliceBytes, requestBytes.endIndex)]
        sentBytes += slice.count
        var out = channel.allocator.buffer(capacity: slice.count)
        out.writeBytes(slice)
        channel.writeAndFlush(out).whenSuccess { self.sendNextSlice(channel) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !completed else { return }
        var buf = unwrapInboundIn(data)
        guard let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty else { return }

        do {
            if let response = try parser.feed(Data(bytes)) {
                completed = true
                promise.succeed(response)
                context.close(promise: nil)
            }
        } catch {
            completed = true
            promise.fail(error)
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        guard !completed else { return }
        do {
            if let response = try parser.finishEOF() {
                completed = true
                promise.succeed(response)
            } else {
                completed = true
                promise.fail(RetroProxyServerError.upstreamClosed)
            }
        } catch {
            completed = true
            promise.fail(error)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard event is IdleStateHandler.IdleStateEvent else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        guard !completed else { return }
        completed = true
        promise.fail(RetroProxyServerError.upstreamTimeout)
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // Many HTTPS servers close TCP after sending a full HTTP/1.1 `Connection: close`
        // response without sending a TLS close_notify alert (RFC 8446 §6.1). Treat that as the
        // end of the response. Any other error, such as a reset, cuts the response off.
        if !completed, parser.hasReceivedData, case NIOSSLError.uncleanShutdown = error {
            if let resp = try? parser.finishEOF() {
                completed = true
                promise.succeed(resp)
                context.close(promise: nil)
                return
            }
        }
        if !completed {
            completed = true
            promise.fail(error)
        }
        context.close(promise: nil)
    }
}

// MARK: - Bidirectional Backpressure-Aware Byte Relay Helper

/// Zero-copy SwiftNIO `ByteBuffer` forwarding handler shared by `HTTP CONNECT` tunnels
/// and ``RetroTLSBridgeServer`` bidirectional pipes.
///
/// Implements two critical TCP streaming guarantees for slow Classic Mac clients (e.g.
/// 68k Macs over MacTCP / LocalTalk):
/// 1. **Backpressure:** When `!peer.isWritable`, pauses reads on the local source channel
///    (`ChannelOptions.autoRead = false`); when the peer channel drains and becomes writable
///    again, its paired `ProxyByteRelayHandler` receives `channelWritabilityChanged` and
///    resumes reads on its `peer` (the paused source channel).
/// 2. **Graceful write drain on EOF:** On `channelInactive`, enqueues a zero-byte flush
///    barrier on `peer` and waits for all queued outbound writes to complete before calling
///    `peer.close(promise: nil)`, preventing truncated tails on slow receivers.
///
/// `@unchecked` because SwiftNIO calls it, and it changes its variables, only on the event loop of its channel.
final class ProxyByteRelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let peer: any Channel
    private let onBytes: (@Sendable (UInt64) -> Void)?
    private let onClose: (@Sendable () -> Void)?
    private var didNotifyClose = false

    init(
        peer: any Channel,
        onBytes: (@Sendable (UInt64) -> Void)? = nil,
        onClose: (@Sendable () -> Void)? = nil
    ) {
        self.peer = peer
        self.onBytes = onBytes
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        let count = UInt64(buf.readableBytes)
        if count > 0 {
            onBytes?(count)
            peer.writeAndFlush(buf, promise: nil)
            // Apply TCP backpressure: pause reading from the fast sender while the slow
            // peer's outbound write buffer exceeds its high-water mark.
            if !peer.isWritable {
                _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
            }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        // When THIS channel drops below its write low-water mark and becomes writable again,
        // resume reading on `peer` (which was paused when writing into this channel).
        if context.channel.isWritable {
            _ = peer.setOption(ChannelOptions.autoRead, value: true)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is IdleStateHandler.IdleStateEvent {
            context.close(promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        notifyClosed()
        closePeer()
    }

    /// Drain all previously queued writes on `peer` via an ordered zero-byte flush
    /// barrier before closing `peer`, so slow Classic Mac TCP stacks receive every byte.
    private func closePeer() {
        let targetPeer = peer
        targetPeer.eventLoop.execute {
            let drainMarker = targetPeer.allocator.buffer(capacity: 0)
            targetPeer.writeAndFlush(drainMarker).whenComplete { _ in
                targetPeer.close(promise: nil)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        notifyClosed()
        context.close(promise: nil)
        // Many servers end TLS by closing the connection without a close_notify, which arrives here as
        // `NIOSSLError.uncleanShutdown`. What they sent before it still counts.
        closePeer()
    }

    private func notifyClosed() {
        if !didNotifyClose {
            didNotifyClose = true
            onClose?()
        }
    }
}

#endif
