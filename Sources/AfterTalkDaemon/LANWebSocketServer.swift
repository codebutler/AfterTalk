// LANWebSocketServer.swift
// AfterTalkDaemon
//
// Phase 4: Optional air-gapped local LAN HTTP/HTTPS + RFC 6455 WebSocket (`/ws`)
// and streaming HTTP file transfer (`/api/v1/transfers/{id}`) fallback server
// plus fingerprint-pinned client connectors.
//
// Specifications cited:
// - RFC 6455: The WebSocket Protocol (binary frames carrying Plane 1 CBOR 0x01
//   and Plane 2 Binary Tunnel 0x02 identically to the WebRTC "admin" DataChannel)
// - RFC 9110 / RFC 9112: HTTP/1.1 semantics & streaming request/response bodies
// - RFC 8446 / RFC 5280: TLS 1.3 / X.509 v3 self-signed certificate pinning via
//   SHA-256 certificate digest verification
//
// Concurrency safety:
// - 100% non-blocking SwiftNIO EventLoop I/O (NIOPosix, NIOHTTP1, NIOWebSocket,
//   NIOSSL) with zero blocking POSIX calls on Swift's cooperative thread pool.

#if !os(WASI)

public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Crypto
@preconcurrency import NIOCore
@preconcurrency import NIOPosix
@preconcurrency import NIOHTTP1
@preconcurrency import NIOWebSocket
import NIOSSL
public import AppleTalkP2P

// MARK: - Bound LAN Server Info

/// Runtime metadata for an active ``LANWebSocketServer`` listener.
public struct LANFallbackServerInfo: Codable, Equatable, Sendable {
    public let bindHost: String
    public let port: UInt16
    public let tlsEnabled: Bool
    public let tlsMode: RemoteTLSMode
    public let tlsSHA256Fingerprint: String?
    public let tlsShortFingerprint: String?
    public let httpBaseURL: String
    public let webSocketURL: String

    enum CodingKeys: String, CodingKey {
        case bindHost = "bind_host"
        case port
        case tlsEnabled = "tls_enabled"
        case tlsMode = "tls_mode"
        case tlsSHA256Fingerprint = "tls_sha256_fingerprint"
        case tlsShortFingerprint = "tls_short_fingerprint"
        case httpBaseURL = "http_base_url"
        case webSocketURL = "websocket_url"
    }
}

/// Summary returned by streaming `PUT /api/v1/transfers/{id}` and
/// `LANHTTPTransferClient`.
public struct LANHTTPTransferReceipt: Codable, Equatable, Sendable {
    public let transferID: String
    public let path: String
    public let byteCount: UInt64
    public let sha256Hex: String

    enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case path
        case byteCount = "bytes"
        case sha256Hex = "sha256"
    }
}

// MARK: - LAN WebSocket & Streaming HTTP Fallback Server

/// Optional air-gapped LAN HTTPS/WSS fallback server exposing:
/// - `GET /ws`: RFC 6455 WebSocket running the **exact same** Plane 1 CBOR (`0x01`)
///   and Plane 2 Binary Tunnel (`0x02`) protocol as the WebRTC `"admin"` DataChannel.
/// - `PUT /api/v1/transfers/{id}?path=...`: Ed25519-authenticated streaming file upload
///   with incremental SHA-256 verification and `allowedBrowseRoots` sandboxing.
/// - `GET /api/v1/transfers/{id}?path=...`: Ed25519-authenticated streaming file download
///   with `Content-Length` and `X-AfterTalk-SHA256` digest header.
/// - `GET /healthz`: Lightweight JSON daemon health & TLS fingerprint summary.
/// - `GET /` & `GET /admin/...`: Optional static Browser Admin GUI assets.
public actor LANWebSocketServer {
    public typealias TunnelOpenHandler = LocalAdminControlServer.TunnelOpenHandler

    private let dispatcher: RemoteAdminDispatcher
    private let daemonIdentity: NodeIdentity
    private let config: RemoteLANFallbackConfig
    private let tlsDirectory: URL?
    private let adminAssetsDirectory: URL?
    private let onOpenTunnelChannel: TunnelOpenHandler?

    private var group: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    public private(set) var serverInfo: LANFallbackServerInfo?

    public init(
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        config: RemoteLANFallbackConfig,
        tlsDirectory: URL? = nil,
        adminAssetsDirectory: URL? = nil,
        onOpenTunnelChannel: TunnelOpenHandler? = nil
    ) {
        self.dispatcher = dispatcher
        self.daemonIdentity = daemonIdentity
        self.config = config
        self.tlsDirectory = tlsDirectory
        self.adminAssetsDirectory = adminAssetsDirectory
        self.onOpenTunnelChannel = onOpenTunnelChannel
    }

    /// Starts the LAN HTTP/HTTPS + WS/WSS server and returns its bound listener metadata.
    public func start() async throws -> LANFallbackServerInfo {
        if let existing = serverInfo { return existing }

        let daemonCfg = await dispatcher.currentConfig()
        let (sslContext, tlsSHA256, tlsShort) = try buildServerSSLContext(hostName: daemonCfg.hostName)

        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let disp = dispatcher
        let identity = daemonIdentity
        let openHandler = onOpenTunnelChannel
        let assetsDir = config.serveBrowserAdminGUI ? adminAssetsDirectory : nil
        let capturedSHA256 = tlsSHA256

        let bootstrap = ServerBootstrap(group: elg)
            .serverChannelOption(.backlog, value: 128)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let wsUpgrader = NIOWebSocketServerUpgrader(
                    maxFrameSize: 16 * 1024 * 1024,
                    automaticErrorHandling: true,
                    shouldUpgrade: { ch, head in
                        // Accept RFC 6455 upgrades on `/ws` (ignoring query string).
                        let pathOnly = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
                        guard pathOnly == "/ws" else {
                            return ch.eventLoop.makeSucceededFuture(nil)
                        }
                        return ch.eventLoop.makeSucceededFuture(HTTPHeaders())
                    },
                    upgradePipelineHandler: { ch, _ in
                        let (frameStream, frameCont) = AsyncStream.makeStream(of: Data.self)
                        let wsHandler = LANWebSocketInboundHandler(continuation: frameCont)
                        return ch.pipeline.addHandler(wsHandler).map {
                            let transport = WebSocketAdminFrameTransport(
                                channel: ch,
                                incomingFrames: frameStream,
                                maskOutboundFrames: false
                            )
                            Task {
                                await LocalAdminControlServer.runAdminSession(
                                    transport: transport,
                                    dispatcher: disp,
                                    daemonIdentity: identity,
                                    onOpenTunnelChannel: openHandler
                                )
                            }
                        }
                    }
                )

                let httpHandler = LANHTTPRequestHandler(
                    dispatcher: disp,
                    daemonIdentity: identity,
                    tlsSHA256Fingerprint: capturedSHA256,
                    adminAssetsDirectory: assetsDir
                )

                let upgradeConfig: NIOHTTPServerUpgradeConfiguration = (
                    upgraders: [wsUpgrader],
                    completionHandler: { ctx in
                        ctx.pipeline.removeHandler(httpHandler, promise: nil)
                    }
                )

                do {
                    if let sslContext {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
                    }
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withServerUpgrade: upgradeConfig)
                    try channel.pipeline.syncOperations.addHandler(httpHandler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        let ch: any Channel
        do {
            ch = try await bootstrap.bind(host: config.bindHost, port: Int(config.port)).get()
        } catch {
            try? await elg.shutdownGracefully()
            throw error
        }

        let actualPort = UInt16(ch.localAddress?.port ?? Int(config.port))
        let displayHost = (config.bindHost == "0.0.0.0" || config.bindHost == "::") ? "127.0.0.1" : config.bindHost
        let tlsOn = sslContext != nil
        let httpScheme = tlsOn ? "https" : "http"
        let wsScheme = tlsOn ? "wss" : "ws"

        let info = LANFallbackServerInfo(
            bindHost: config.bindHost,
            port: actualPort,
            tlsEnabled: tlsOn,
            tlsMode: config.tlsMode,
            tlsSHA256Fingerprint: tlsSHA256,
            tlsShortFingerprint: tlsShort,
            httpBaseURL: "\(httpScheme)://\(displayHost):\(actualPort)",
            webSocketURL: "\(wsScheme)://\(displayHost):\(actualPort)/ws"
        )
        self.group = elg
        self.serverChannel = ch
        self.serverInfo = info
        return info
    }

    /// Stops the LAN HTTP/HTTPS + WS/WSS server cleanly.
    public func stop() async {
        serverInfo = nil
        if let ch = serverChannel {
            serverChannel = nil
            try? await ch.close().get()
        }
        if let elg = group {
            group = nil
            try? await elg.shutdownGracefully()
        }
    }

    private func buildServerSSLContext(hostName: String) throws -> (NIOSSLContext?, String?, String?) {
        switch config.tlsMode {
        case .behindReverseProxy:
            return (nil, nil, nil)

        case .autoSelfSigned:
            var sanIPs = ["127.0.0.1"]
            if config.bindHost != "0.0.0.0" && config.bindHost != "::" && config.bindHost != "127.0.0.1" {
                sanIPs.append(config.bindHost)
            }
            let identity: SelfSignedTLSIdentity
            if let dir = tlsDirectory {
                let certURL = dir.appendingPathComponent("lan-tls-cert.pem")
                let keyURL = dir.appendingPathComponent("lan-tls-key.pem")
                identity = try SelfSignedTLSIdentity.loadOrCreate(
                    certPath: certURL,
                    keyPath: keyURL,
                    commonName: hostName,
                    sanDNSNames: ["localhost", "aftertalk.local"],
                    sanIPv4Addresses: sanIPs
                )
            } else {
                identity = try SelfSignedTLSIdentity.generate(
                    commonName: hostName,
                    sanDNSNames: ["localhost", "aftertalk.local"],
                    sanIPv4Addresses: sanIPs
                )
            }
            let tlsCfg = try identity.makeServerTLSConfiguration()
            return (try NIOSSLContext(configuration: tlsCfg), identity.sha256Fingerprint, identity.shortFingerprint)

        case .customCertificate:
            guard let certPath = config.certificatePath, !certPath.isEmpty,
                  let keyPath = config.privateKeyPath, !keyPath.isEmpty else {
                throw DaemonError.invalidConfig("LAN fallback tls_mode 'custom_certificate' requires certificate_path and private_key_path.")
            }
            let certs = try NIOSSLCertificate.fromPEMFile(DaemonConfigStore.expandPath(certPath))
            guard let leaf = certs.first else {
                throw DaemonError.invalidConfig("No X.509 certificate found in '\(certPath)'.")
            }
            let key = try NIOSSLPrivateKey(file: DaemonConfigStore.expandPath(keyPath), format: .pem)
            let tlsCfg = TLSConfiguration.makeServerConfiguration(
                certificateChain: certs.map { .certificate($0) },
                privateKey: .privateKey(key)
            )
            let fp = try SelfSignedTLSIdentity.sha256Fingerprint(of: leaf)
            let clean = SelfSignedTLSIdentity.normalizeFingerprint(fp)
            let short = "\(clean.prefix(4))-\(clean.dropFirst(4).prefix(4))"
            return (try NIOSSLContext(configuration: tlsCfg), fp, short)
        }
    }
}

// MARK: - Ed25519 HTTP Request Signing Helper

/// Ed25519 request-header authenticator for streaming `/api/v1/transfers/{id}` HTTP calls.
///
/// Header contract:
/// - `X-AfterTalk-Peer`: Client Bech32 `aft1...` peer code (or hex signing pubkey)
/// - `X-AfterTalk-Timestamp`: Unix epoch seconds (integer string; ±120 s replay window)
/// - `X-AfterTalk-Signature`: Base64 Ed25519 signature over `"<METHOD>\n<URI>\n<TIMESTAMP>"`
public enum LANHTTPAuth {
    public static func makeHeaders(
        method: String,
        uri: String,
        clientIdentity: NodeIdentity,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> [(String, String)] {
        let ts = String(timestamp)
        let transcript = Data("\(method.uppercased())\n\(uri)\n\(ts)".utf8)
        let sig = try clientIdentity.sign(transcript)
        return [
            ("X-AfterTalk-Peer", clientIdentity.peerCode),
            ("X-AfterTalk-Timestamp", ts),
            ("X-AfterTalk-Signature", sig.base64EncodedString()),
        ]
    }

    static func verify(
        method: String,
        uri: String,
        headers: HTTPHeaders,
        dispatcher: RemoteAdminDispatcher
    ) async -> AdminRole? {
        guard let peer = headers.first(name: "X-AfterTalk-Peer"),
              let tsRaw = headers.first(name: "X-AfterTalk-Timestamp"),
              let ts = Int64(tsRaw),
              let sigB64 = headers.first(name: "X-AfterTalk-Signature"),
              let sig = Data(base64Encoded: sigB64) else {
            return nil
        }
        let now = Int64(Date().timeIntervalSince1970)
        guard abs(now - ts) <= 120 else { return nil }
        guard let role = await dispatcher.roleForPeer(peer) else { return nil }
        guard let ref = try? NodeIdentity.parsePeerReference(peer) else { return nil }
        let transcript = Data("\(method.uppercased())\n\(uri)\n\(tsRaw)".utf8)
        guard NodeIdentity.verify(signature: sig, for: transcript, publicKey: ref.signingPublicKey) else {
            return nil
        }
        return role
    }
}

// MARK: - Server HTTP Handler (`/healthz`, `/api/v1/transfers/{id}`, static `/admin/`)

private final class LANHTTPRequestHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let dispatcher: RemoteAdminDispatcher
    private let daemonIdentity: NodeIdentity
    private let tlsSHA256Fingerprint: String?
    private let adminAssetsDirectory: URL?

    private var currentHead: HTTPRequestHead?
    private var uploadTempURL: URL?
    private var uploadHandle: FileHandle?
    private var uploadHasher: SHA256?
    private var uploadBytes: UInt64 = 0
    private var uploadTargetPath: String?
    private var uploadTransferID: String?
    private var uploadError: String?

    init(
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        tlsSHA256Fingerprint: String?,
        adminAssetsDirectory: URL?
    ) {
        self.dispatcher = dispatcher
        self.daemonIdentity = daemonIdentity
        self.tlsSHA256Fingerprint = tlsSHA256Fingerprint
        self.adminAssetsDirectory = adminAssetsDirectory
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            resetUploadState()
            currentHead = head
            if head.method == .PUT, let tid = Self.parseTransferID(head.uri) {
                uploadTransferID = tid
                uploadTargetPath = Self.queryParam("path", in: head.uri)
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("aft-lan-upload-\(UUID().uuidString).tmp")
                guard FileManager.default.createFile(atPath: tmp.path, contents: nil) else {
                    uploadError = "Failed to create temporary upload file at '\(tmp.path)'."
                    return
                }
                do {
                    uploadHandle = try FileHandle(forWritingTo: tmp)
                    uploadTempURL = tmp
                    uploadHasher = SHA256()
                } catch {
                    uploadError = error.localizedDescription
                }
            }

        case .body(var buf):
            if let handle = uploadHandle, uploadError == nil,
               let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty {
                let chunk = Data(bytes)
                do {
                    try handle.write(contentsOf: chunk)
                    uploadHasher?.update(data: chunk)
                    uploadBytes += UInt64(chunk.count)
                } catch {
                    uploadError = error.localizedDescription
                }
            }

        case .end:
            guard let head = currentHead else { return }
            let channel = context.channel
            let tmpURL = uploadTempURL
            let handle = uploadHandle
            let hasher = uploadHasher
            let bytes = uploadBytes
            let targetPath = uploadTargetPath
            let transferID = uploadTransferID
            let upErr = uploadError

            uploadHandle = nil
            uploadTempURL = nil
            uploadHasher = nil
            uploadBytes = 0
            uploadTargetPath = nil
            uploadTransferID = nil
            uploadError = nil
            currentHead = nil

            let disp = dispatcher
            let tlsFP = tlsSHA256Fingerprint
            let assetsDir = adminAssetsDirectory

            Task {
                try? handle?.close()
                await Self.handleCompletedRequest(
                    head: head,
                    channel: channel,
                    dispatcher: disp,
                    tlsSHA256Fingerprint: tlsFP,
                    adminAssetsDirectory: assetsDir,
                    uploadTempURL: tmpURL,
                    uploadHasher: hasher,
                    uploadBytes: bytes,
                    uploadTargetPath: targetPath,
                    uploadTransferID: transferID,
                    uploadError: upErr
                )
            }
        }
    }

    private func resetUploadState() {
        try? uploadHandle?.close()
        uploadHandle = nil
        if let tmp = uploadTempURL {
            try? FileManager.default.removeItem(at: tmp)
        }
        uploadTempURL = nil
        uploadHasher = nil
        uploadBytes = 0
        uploadTargetPath = nil
        uploadTransferID = nil
        uploadError = nil
    }

    private static func handleCompletedRequest(
        head: HTTPRequestHead,
        channel: any Channel,
        dispatcher: RemoteAdminDispatcher,
        tlsSHA256Fingerprint: String?,
        adminAssetsDirectory: URL?,
        uploadTempURL: URL?,
        uploadHasher: SHA256?,
        uploadBytes: UInt64,
        uploadTargetPath: String?,
        uploadTransferID: String?,
        uploadError: String?
    ) async {
        defer {
            if let tmp = uploadTempURL {
                try? FileManager.default.removeItem(at: tmp)
            }
        }

        let pathOnly = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri

        // 1. Lightweight health check endpoint
        if head.method == .GET && pathOnly == "/healthz" {
            let cfg = await dispatcher.currentConfig()
            var payload: [String: Any] = [
                "ok": true,
                "host_name": cfg.hostName,
                "host_id": cfg.hostID,
                "platform": DaemonHostCapabilities.currentHost(hostName: cfg.hostName, hostID: cfg.hostID).platform,
            ]
            if let tlsSHA256Fingerprint {
                payload["tls_sha256_fingerprint"] = tlsSHA256Fingerprint
            }
            let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{\"ok\":true}".utf8)
            await writeSimpleResponse(channel: channel, status: .ok, contentType: "application/json", body: body)
            return
        }

        // 2. Streaming HTTP file upload: PUT /api/v1/transfers/{id}?path=<remotePath>
        if head.method == .PUT, let tid = uploadTransferID {
            guard let role = await LANHTTPAuth.verify(method: "PUT", uri: head.uri, headers: head.headers, dispatcher: dispatcher) else {
                await writeJSONError(channel: channel, status: .unauthorized, message: "Missing or invalid Ed25519 admin authorization headers.")
                return
            }
            guard role == .admin else {
                await writeJSONError(channel: channel, status: .forbidden, message: "File upload requires the 'admin' role.")
                return
            }
            if let uploadError {
                await writeJSONError(channel: channel, status: .internalServerError, message: uploadError)
                return
            }
            guard let rawPath = uploadTargetPath, !rawPath.isEmpty, let tmpURL = uploadTempURL, let hasher = uploadHasher else {
                await writeJSONError(channel: channel, status: .badRequest, message: "Missing 'path' query parameter.")
                return
            }
            let cfg = await dispatcher.currentConfig()
            let resolved: URL
            do {
                resolved = try ChunkedFileTransfer.validatePath(rawPath, config: cfg)
            } catch {
                await writeJSONError(channel: channel, status: .forbidden, message: error.localizedDescription)
                return
            }

            let digestHex = Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
            if let expectedSHA = head.headers.first(name: "X-AfterTalk-SHA256")?.lowercased(),
               !expectedSHA.isEmpty, expectedSHA != digestHex {
                await writeJSONError(channel: channel, status: .badRequest, message: "Uploaded SHA-256 mismatch (expected \(expectedSHA), got \(digestHex)).")
                return
            }

            do {
                let fm = FileManager.default
                try fm.createDirectory(at: resolved.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: resolved.path) {
                    try fm.removeItem(at: resolved)
                }
                try fm.moveItem(at: tmpURL, to: resolved)
                let receipt = LANHTTPTransferReceipt(
                    transferID: tid,
                    path: resolved.path,
                    byteCount: uploadBytes,
                    sha256Hex: digestHex
                )
                let body = try JSONEncoder().encode(receipt)
                await writeSimpleResponse(channel: channel, status: .ok, contentType: "application/json", body: body)
            } catch {
                await writeJSONError(channel: channel, status: .internalServerError, message: error.localizedDescription)
            }
            return
        }

        // 3. Streaming HTTP file download: GET /api/v1/transfers/{id}?path=<remotePath>
        if head.method == .GET, parseTransferID(head.uri) != nil {
            guard await LANHTTPAuth.verify(method: "GET", uri: head.uri, headers: head.headers, dispatcher: dispatcher) != nil else {
                await writeJSONError(channel: channel, status: .unauthorized, message: "Missing or invalid Ed25519 admin authorization headers.")
                return
            }
            guard let rawPath = queryParam("path", in: head.uri), !rawPath.isEmpty else {
                await writeJSONError(channel: channel, status: .badRequest, message: "Missing 'path' query parameter.")
                return
            }
            let cfg = await dispatcher.currentConfig()
            let resolved: URL
            do {
                resolved = try ChunkedFileTransfer.validatePath(rawPath, config: cfg)
            } catch {
                await writeJSONError(channel: channel, status: .forbidden, message: error.localizedDescription)
                return
            }
            guard FileManager.default.fileExists(atPath: resolved.path) else {
                await writeJSONError(channel: channel, status: .notFound, message: "File not found.")
                return
            }

            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
                let totalSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                // Compute SHA-256 in streaming 64 KiB chunks off-event-loop so header is accurate.
                let sha256Hex = try computeFileSHA256(at: resolved)
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: "application/octet-stream")
                headers.add(name: "Content-Length", value: String(totalSize))
                headers.add(name: "X-AfterTalk-SHA256", value: sha256Hex)
                headers.add(name: "Connection", value: "close")
                let respHead = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
                try await channel.writeAndFlush(HTTPServerResponsePart.head(respHead)).get()

                let fh = try FileHandle(forReadingFrom: resolved)
                defer { try? fh.close() }
                while let chunk = try fh.read(upToCount: 65_536), !chunk.isEmpty {
                    var buf = channel.allocator.buffer(capacity: chunk.count)
                    buf.writeBytes(chunk)
                    try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buf))).get()
                }
                try await channel.writeAndFlush(HTTPServerResponsePart.end(nil)).get()
                try? await channel.close().get()
            } catch {
                await writeJSONError(channel: channel, status: .internalServerError, message: error.localizedDescription)
            }
            return
        }

        // 4. Optional static Browser Admin GUI assets (`GET /` or `GET /admin/...`)
        if head.method == .GET, let assetsDir = adminAssetsDirectory {
            let rel: String
            if pathOnly == "/" || pathOnly == "/admin" || pathOnly == "/admin/" {
                rel = "index.html"
            } else if pathOnly.hasPrefix("/admin/") {
                rel = String(pathOnly.dropFirst("/admin/".count))
            } else {
                rel = String(pathOnly.dropFirst(1))
            }
            if !rel.contains("..") {
                let candidate = assetsDir.appendingPathComponent(rel).standardizedFileURL
                let baseStd = assetsDir.standardizedFileURL.path
                if candidate.path.hasPrefix(baseStd),
                   let data = try? Data(contentsOf: candidate) {
                    await writeSimpleResponse(
                        channel: channel,
                        status: .ok,
                        contentType: mimeType(for: candidate.pathExtension),
                        body: data
                    )
                    return
                }
            }
        }

        await writeJSONError(channel: channel, status: .notFound, message: "Not found: \(pathOnly)")
    }

    private static func parseTransferID(_ uri: String) -> String? {
        let pathOnly = uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? uri
        let prefix = "/api/v1/transfers/"
        guard pathOnly.hasPrefix(prefix) else { return nil }
        let rest = String(pathOnly.dropFirst(prefix.count))
        return rest.isEmpty ? nil : rest
    }

    private static func queryParam(_ name: String, in uri: String) -> String? {
        guard let comps = URLComponents(string: "http://localhost" + uri) else { return nil }
        return comps.queryItems?.first(where: { $0.name == name })?.value
    }

    private static func computeFileSHA256(at url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }

    private static func writeJSONError(channel: any Channel, status: HTTPResponseStatus, message: String) async {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data("{\"error\":\"error\"}".utf8)
        await writeSimpleResponse(channel: channel, status: status, contentType: "application/json", body: body)
    }

    private static func writeSimpleResponse(
        channel: any Channel,
        status: HTTPResponseStatus,
        contentType: String,
        body: Data
    ) async {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: contentType)
        headers.add(name: "Content-Length", value: String(body.count))
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        var buf = channel.allocator.buffer(capacity: body.count)
        buf.writeBytes(body)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
        _ = try? await channel.writeAndFlush(HTTPServerResponsePart.end(nil)).get()
        try? await channel.close().get()
    }
}

// MARK: - RFC 6455 Binary WebSocket Frame Transport

/// Adapts an upgraded RFC 6455 `NIOWebSocket` channel into ``AdminFrameTransport``
/// so Plane 1 CBOR (`0x01`) and Plane 2 Binary Tunnel (`0x02`) run unchanged over
/// air-gapped LAN `ws://` / `wss://`.
final class WebSocketAdminFrameTransport: AdminFrameTransport, @unchecked Sendable {
    private let channel: any Channel
    let incomingFrames: AsyncStream<Data>
    private let maskOutboundFrames: Bool
    private let ownedGroup: MultiThreadedEventLoopGroup?

    init(
        channel: any Channel,
        incomingFrames: AsyncStream<Data>,
        maskOutboundFrames: Bool,
        ownedGroup: MultiThreadedEventLoopGroup? = nil
    ) {
        self.channel = channel
        self.incomingFrames = incomingFrames
        self.maskOutboundFrames = maskOutboundFrames
        self.ownedGroup = ownedGroup
    }

    func sendFrame(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        let maskKey: WebSocketMaskingKey? = maskOutboundFrames
            ? WebSocketMaskingKey([
                UInt8.random(in: 0...255),
                UInt8.random(in: 0...255),
                UInt8.random(in: 0...255),
                UInt8.random(in: 0...255),
            ])
            : nil
        let frame = WebSocketFrame(fin: true, opcode: .binary, maskKey: maskKey, data: buf)
        try await channel.writeAndFlush(frame).get()
    }

    func close() async {
        try? await channel.close().get()
        if let ownedGroup {
            try? await ownedGroup.shutdownGracefully()
        }
    }
}

private final class LANWebSocketInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let continuation: AsyncStream<Data>.Continuation
    private var fragmentedBuffer = Data()
    private var inFragment = false

    init(continuation: AsyncStream<Data>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        var unmasked = frame.unmaskedData
        let bytes = unmasked.readBytes(length: unmasked.readableBytes) ?? []

        switch frame.opcode {
        case .binary:
            if frame.fin {
                continuation.yield(Data(bytes))
            } else {
                fragmentedBuffer = Data(bytes)
                inFragment = true
            }
        case .continuation:
            if inFragment {
                fragmentedBuffer.append(contentsOf: bytes)
                if frame.fin {
                    let full = fragmentedBuffer
                    fragmentedBuffer.removeAll(keepingCapacity: false)
                    inFragment = false
                    continuation.yield(full)
                }
            }
        case .ping:
            var pongBuf = context.channel.allocator.buffer(capacity: bytes.count)
            pongBuf.writeBytes(bytes)
            let pong = WebSocketFrame(fin: true, opcode: .pong, data: pongBuf)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .connectionClose:
            continuation.finish()
            context.close(promise: nil)
        default:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        continuation.finish()
        context.close(promise: nil)
    }
}

// MARK: - Fingerprint-Pinned Client Connectors (`ws://`, `wss://`, `http://`, `https://`)

/// Client connector speaking the exact same CBOR + Binary Tunnel admin protocol
/// over an air-gapped LAN `ws://` or fingerprint-pinned `wss://` endpoint.
public enum LANWebSocketClientConnector {
    /// Performs a lightweight, non-blocking TLS handshake probe against a `wss://`
    /// endpoint to retrieve the server's leaf X.509 certificate SHA-256 fingerprint
    /// for Trust-On-First-Use (TOFU) verification before transmitting any credentials.
    public static func probeServerCertificateFingerprint(
        webSocketURL: String,
        timeoutSeconds: Int64 = 6
    ) async throws -> String {
        try await probeServerCertificateInfo(
            webSocketURL: webSocketURL,
            timeoutSeconds: timeoutSeconds
        ).sha256Fingerprint
    }

    /// Performs a lightweight, non-blocking TLS handshake probe against a `wss://`
    /// endpoint to retrieve the server's leaf X.509 certificate metadata and SHA-256
    /// fingerprint for Trust-On-First-Use (TOFU) verification before transmitting any credentials.
    public static func probeServerCertificateInfo(
        webSocketURL: String,
        timeoutSeconds: Int64 = 6
    ) async throws -> TLSCertificateSummary {
        guard let url = URL(string: webSocketURL),
              url.scheme?.lowercased() == "wss",
              let host = url.host, !host.isEmpty else {
            throw DaemonError.invalidArgument("Expected a wss:// URL to inspect TLS certificate.")
        }
        let port = url.port ?? 443
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var tlsCfg = TLSConfiguration.makeClientConfiguration()
        tlsCfg.certificateVerification = .noHostnameVerification
        let sslContext = try NIOSSLContext(configuration: tlsCfg)
        let sniHost = isIPLiteral(host) ? nil : host
        let summaryPromise = group.next().makePromise(of: TLSCertificateSummary.self)

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(timeoutSeconds))
            .channelInitializer { channel in
                do {
                    let handler = try NIOSSLClientHandler(
                        context: sslContext,
                        serverHostname: sniHost,
                        customVerificationCallback: { certs, verifyPromise in
                            if let leaf = certs.first,
                               let summary = try? SelfSignedTLSIdentity.summarizeCertificate(leaf) {
                                summaryPromise.succeed(summary)
                            } else {
                                summaryPromise.fail(DaemonError.operationFailed("Server did not present a readable TLS certificate."))
                            }
                            // Terminate probe immediately after reading the leaf certificate;
                            // no HTTP/WebSocket or admin credentials are ever sent during probe.
                            verifyPromise.succeed(.failed)
                        }
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    summaryPromise.fail(error)
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        let channel: any Channel
        do {
            channel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }

        let timer = channel.eventLoop.scheduleTask(in: .seconds(timeoutSeconds)) {
            summaryPromise.fail(DaemonError.operationFailed("Timed out waiting for TLS certificate from \(host):\(port)."))
            channel.close(promise: nil)
        }
        channel.closeFuture.whenComplete { _ in
            timer.cancel()
            summaryPromise.fail(DaemonError.operationFailed("Connection closed before TLS certificate was received."))
        }

        do {
            let summary = try await summaryPromise.futureResult.get()
            timer.cancel()
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            return summary
        } catch {
            timer.cancel()
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// Connects to `ws://host:port/ws` or `wss://host:port/ws`, verifies optional
    /// SHA-256 TLS certificate pinning, and performs single-use `aftadmin1...` pairing.
    public static func connectAndPair(
        webSocketURL: String,
        clientIdentity: NodeIdentity,
        clientLabel: String,
        pairingKey: AdminPairingKey,
        expectedTLSFingerprint: String? = nil
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let req = try AdminPairingAuthority.makePairingRequest(
            clientIdentity: clientIdentity,
            clientLabel: clientLabel,
            pairingKey: pairingKey
        )
        return try await connect(
            webSocketURL: webSocketURL,
            handshake: .pair(req),
            expectedTLSFingerprint: expectedTLSFingerprint
        )
    }

    /// Connects to `ws://host:port/ws` or `wss://host:port/ws` with an already-paired
    /// Ed25519 client identity and optional SHA-256 TLS fingerprint pinning.
    public static func connectAuthenticated(
        webSocketURL: String,
        clientIdentity: NodeIdentity,
        daemonPeerID: String,
        expectedTLSFingerprint: String? = nil
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let hs = try LocalAdminControlClientConnector.makeAuthHandshake(
            clientIdentity: clientIdentity,
            daemonPeerID: daemonPeerID
        )
        return try await connect(
            webSocketURL: webSocketURL,
            handshake: hs,
            expectedTLSFingerprint: expectedTLSFingerprint
        )
    }

    private static func connect(
        webSocketURL: String,
        handshake: AdminDirectHandshake,
        expectedTLSFingerprint: String?
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        guard let url = URL(string: webSocketURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "ws" || scheme == "wss"),
              let host = url.host else {
            throw DaemonError.invalidArgument("Invalid WebSocket URL '\(webSocketURL)' (expected ws:// or wss://).")
        }
        let useTLS = (scheme == "wss")
        let port = url.port ?? (useTLS ? 443 : 80)
        let path = url.path.isEmpty ? "/ws" : url.path

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let sslContext = try makePinnedClientSSLContext(useTLS: useTLS, expectedFingerprint: expectedTLSFingerprint)
        let expectedNorm = expectedTLSFingerprint.map(SelfSignedTLSIdentity.normalizeFingerprint)

        let (rawStream, rawCont) = AsyncStream.makeStream(of: Data.self)
        let upgradePromise = group.next().makePromise(of: (any Channel).self)
        let sniHost = isIPLiteral(host) ? nil : host

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(8))
            .channelInitializer { channel in
                let httpHandler = LANWSClientUpgradeRequestHandler(host: "\(host):\(port)", path: path)
                let wsUpgrader = NIOWebSocketClientUpgrader(
                    requestKey: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                    maxFrameSize: 16 * 1024 * 1024,
                    automaticErrorHandling: true
                ) { ch, _ in
                    let wsHandler = LANWebSocketInboundHandler(continuation: rawCont)
                    return ch.pipeline.addHandler(wsHandler).map {
                        upgradePromise.succeed(ch)
                    }
                }
                let upgradeCfg: NIOHTTPClientUpgradeConfiguration = (
                    upgraders: [wsUpgrader],
                    completionHandler: { ctx in
                        ctx.pipeline.removeHandler(httpHandler, promise: nil)
                    }
                )
                do {
                    if let sslContext {
                        let sslHandler = try makeClientSSLHandler(
                            context: sslContext,
                            sniHost: sniHost,
                            expectedNormalizedFingerprint: expectedNorm
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers(withClientUpgrade: upgradeCfg)
                    try channel.pipeline.syncOperations.addHandler(httpHandler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        let rawChannel: any Channel
        do {
            rawChannel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }

        let timeoutTask = rawChannel.eventLoop.scheduleTask(in: .seconds(8)) {
            upgradePromise.fail(DaemonError.operationFailed("WebSocket upgrade timed out."))
            rawChannel.close(promise: nil)
        }
        rawChannel.closeFuture.whenComplete { _ in
            timeoutTask.cancel()
            upgradePromise.fail(DaemonError.operationFailed("WebSocket upgrade failed or TLS fingerprint rejected."))
        }

        let upgraded: any Channel
        do {
            upgraded = try await upgradePromise.futureResult.get()
            timeoutTask.cancel()
        } catch {
            timeoutTask.cancel()
            try? await rawChannel.close().get()
            try? await group.shutdownGracefully()
            throw error
        }

        let transport = WebSocketAdminFrameTransport(
            channel: upgraded,
            incomingFrames: rawStream,
            maskOutboundFrames: true,
            ownedGroup: group
        )
        try await transport.sendFrame(try CBORCodableEncoder().encode(handshake))

        var iter = rawStream.makeAsyncIterator()
        guard let ackBytes = await iter.next() else {
            await transport.close()
            throw DaemonError.operationFailed("LAN WebSocket server closed before handshake acknowledgement.")
        }
        let ack = try CBORCodableDecoder().decode(AdminDirectHandshakeAck.self, from: ackBytes)
        if case .rejected(let reason) = ack {
            await transport.close()
            throw DaemonError.unauthorized(reason)
        }

        let (postStream, postCont) = AsyncStream.makeStream(of: Data.self)
        Task {
            var remaining = iter
            while let f = await remaining.next() {
                postCont.yield(f)
            }
            postCont.finish()
        }
        let postTransport = WebSocketAdminFrameTransport(
            channel: upgraded,
            incomingFrames: postStream,
            maskOutboundFrames: true,
            ownedGroup: group
        )
        let client = RemoteAdminClient(transport: postTransport)
        await client.start()
        return (client, ack)
    }
}

/// Non-blocking SwiftNIO HTTP/HTTPS client for streaming `PUT` and `GET`
/// `/api/v1/transfers/{id}` transfers with optional SHA-256 TLS pinning.
public enum LANHTTPTransferClient {
    /// Streams a local file to `PUT <baseURL>/api/v1/transfers/<id>?path=<remotePath>`.
    public static func upload(
        baseURL: String,
        transferID: String = UUID().uuidString,
        localURL: URL,
        remotePath: String,
        clientIdentity: NodeIdentity,
        expectedTLSFingerprint: String? = nil
    ) async throws -> LANHTTPTransferReceipt {
        let data = try Data(contentsOf: localURL)
        let sha = Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? remotePath
        let uri = "/api/v1/transfers/\(transferID)?path=\(encodedPath)"
        var extraHeaders = try LANHTTPAuth.makeHeaders(method: "PUT", uri: uri, clientIdentity: clientIdentity)
        extraHeaders.append(("X-AfterTalk-SHA256", sha))
        extraHeaders.append(("Content-Type", "application/octet-stream"))

        let (status, _, body) = try await performHTTPRequest(
            baseURL: baseURL,
            method: .PUT,
            uri: uri,
            headers: extraHeaders,
            body: data,
            expectedTLSFingerprint: expectedTLSFingerprint
        )
        guard status == .ok else {
            let msg = String(data: body, encoding: .utf8) ?? "HTTP \(status.code)"
            throw DaemonError.operationFailed("LAN HTTP upload failed (\(status.code)): \(msg)")
        }
        return try JSONDecoder().decode(LANHTTPTransferReceipt.self, from: body)
    }

    /// Streams `GET <baseURL>/api/v1/transfers/<id>?path=<remotePath>` to a local file
    /// and verifies `X-AfterTalk-SHA256`.
    public static func download(
        baseURL: String,
        transferID: String = UUID().uuidString,
        remotePath: String,
        localURL: URL,
        clientIdentity: NodeIdentity,
        expectedTLSFingerprint: String? = nil
    ) async throws -> LANHTTPTransferReceipt {
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? remotePath
        let uri = "/api/v1/transfers/\(transferID)?path=\(encodedPath)"
        let extraHeaders = try LANHTTPAuth.makeHeaders(method: "GET", uri: uri, clientIdentity: clientIdentity)

        let (status, respHeaders, body) = try await performHTTPRequest(
            baseURL: baseURL,
            method: .GET,
            uri: uri,
            headers: extraHeaders,
            body: Data(),
            expectedTLSFingerprint: expectedTLSFingerprint
        )
        guard status == .ok else {
            let msg = String(data: body, encoding: .utf8) ?? "HTTP \(status.code)"
            throw DaemonError.operationFailed("LAN HTTP download failed (\(status.code)): \(msg)")
        }
        let actualSHA = Data(SHA256.hash(data: body)).map { String(format: "%02x", $0) }.joined()
        if let expected = respHeaders.first(name: "X-AfterTalk-SHA256")?.lowercased(),
           !expected.isEmpty, expected != actualSHA {
            throw DaemonError.operationFailed("LAN HTTP download SHA-256 mismatch (expected \(expected), got \(actualSHA)).")
        }
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: localURL, options: .atomic)
        return LANHTTPTransferReceipt(
            transferID: transferID,
            path: localURL.path,
            byteCount: UInt64(body.count),
            sha256Hex: actualSHA
        )
    }

    private static func performHTTPRequest(
        baseURL: String,
        method: HTTPMethod,
        uri: String,
        headers: [(String, String)],
        body: Data,
        expectedTLSFingerprint: String?
    ) async throws -> (HTTPResponseStatus, HTTPHeaders, Data) {
        guard let url = URL(string: baseURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host else {
            throw DaemonError.invalidArgument("Invalid HTTP base URL '\(baseURL)'.")
        }
        let useTLS = (scheme == "https")
        let port = url.port ?? (useTLS ? 443 : 80)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let sslContext = try makePinnedClientSSLContext(useTLS: useTLS, expectedFingerprint: expectedTLSFingerprint)
        let expectedNorm = expectedTLSFingerprint.map(SelfSignedTLSIdentity.normalizeFingerprint)
        let sniHost = isIPLiteral(host) ? nil : host

        let respPromise = group.next().makePromise(of: (HTTPResponseStatus, HTTPHeaders, Data).self)
        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(10))
            .channelInitializer { channel in
                do {
                    if let sslContext {
                        let sslHandler = try makeClientSSLHandler(
                            context: sslContext,
                            sniHost: sniHost,
                            expectedNormalizedFingerprint: expectedNorm
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(SimpleHTTPResponseCollector(promise: respPromise))
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        do {
            let ch = try await bootstrap.connect(host: host, port: port).get()
            var httpHeaders = HTTPHeaders()
            httpHeaders.add(name: "Host", value: "\(host):\(port)")
            httpHeaders.add(name: "Content-Length", value: String(body.count))
            httpHeaders.add(name: "Connection", value: "close")
            for (k, v) in headers { httpHeaders.add(name: k, value: v) }

            let reqHead = HTTPRequestHead(version: .http1_1, method: method, uri: uri, headers: httpHeaders)
            let result: (HTTPResponseStatus, HTTPHeaders, Data)
            do {
                try await ch.writeAndFlush(HTTPClientRequestPart.head(reqHead)).get()
                if !body.isEmpty {
                    var offset = 0
                    while offset < body.count {
                        let end = min(body.count, offset + 65_536)
                        var buf = ch.allocator.buffer(capacity: end - offset)
                        buf.writeBytes(body[offset..<end])
                        try await ch.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buf))).get()
                        offset = end
                    }
                }
                try await ch.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
                result = try await respPromise.futureResult.get()
            } catch let requestError {
                // RFC 9112 §6.3: the request is complete once `Content-Length` bytes arrive, so with
                // `Connection: close` (§9.6) the server may answer and close before our zero-byte
                // `.end` write runs, failing it with `ChannelError.ioOnClosedChannel`. The response
                // decides the outcome if one arrived. Closing first (a no-op when already closed)
                // guarantees `channelInactive` settles `respPromise`, so this cannot hang.
                try? await ch.close().get()
                guard let received = try? await respPromise.futureResult.get() else { throw requestError }
                result = received
            }
            try? await ch.close().get()
            try? await group.shutdownGracefully()
            return result
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

// MARK: - Shared Client TLS & HTTP Helpers

private func makePinnedClientSSLContext(useTLS: Bool, expectedFingerprint: String?) throws -> NIOSSLContext? {
    guard useTLS else { return nil }
    var tlsCfg = TLSConfiguration.makeClientConfiguration()
    tlsCfg.applicationProtocols = ["http/1.1"]
    // Keep certificateVerification enabled (never `.none`!) so BoringSSL actually
    // invokes `customVerificationCallback` for strict SHA-256 certificate pinning.
    if expectedFingerprint != nil {
        tlsCfg.certificateVerification = .noHostnameVerification
    }
    return try NIOSSLContext(configuration: tlsCfg)
}

private func makeClientSSLHandler(
    context: NIOSSLContext,
    sniHost: String?,
    expectedNormalizedFingerprint: String?
) throws -> NIOSSLClientHandler {
    if let expected = expectedNormalizedFingerprint {
        return try NIOSSLClientHandler(
            context: context,
            serverHostname: sniHost,
            customVerificationCallback: { certs, promise in
                guard let leaf = certs.first,
                      let actualFP = try? SelfSignedTLSIdentity.sha256Fingerprint(of: leaf) else {
                    promise.succeed(.failed)
                    return
                }
                let actualNorm = SelfSignedTLSIdentity.normalizeFingerprint(actualFP)
                promise.succeed(actualNorm == expected ? .certificateVerified : .failed)
            }
        )
    }
    return try NIOSSLClientHandler(context: context, serverHostname: sniHost)
}

private func isIPLiteral(_ host: String) -> Bool {
    var addr4 = in_addr()
    if host.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 { return true }
    var addr6 = in6_addr()
    if host.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 { return true }
    return false
}

private final class LANWSClientUpgradeRequestHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let host: String
    private let path: String

    init(host: String, path: String) {
        self.host = host
        self.path = path
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: host)
        headers.add(name: "Content-Length", value: "0")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Non-upgrade HTTP error response -> close channel so upgrade promise fails cleanly.
        if case .end = unwrapInboundIn(data) {
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // Close immediately on TLS handshake / certificate-pinning rejection so upgrade fails cleanly.
        context.close(promise: nil)
    }
}

private final class SimpleHTTPResponseCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data)>
    private var status: HTTPResponseStatus = .internalServerError
    private var headers = HTTPHeaders()
    private var body = Data()

    init(promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data)>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            status = head.status
            headers = head.headers
        case .body(var buf):
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            promise.succeed((status, headers, body))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        promise.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        promise.fail(ChannelError.eof)
    }
}

#endif
