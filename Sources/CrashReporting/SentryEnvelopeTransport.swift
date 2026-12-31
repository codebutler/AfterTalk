// SentryEnvelopeTransport.swift
// CrashReporting
//
// Cross-platform HTTP/HTTPS transport for Sentry Envelopes and pending Linux crash
// file upload processor with bounded retries and age-based expiration.

public import Foundation
import Logging
#if os(Linux)
import Glibc
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
#endif

// MARK: - Transport Protocol

/// Minimal HTTP POST transport for transmitting Sentry Envelopes (`application/x-sentry-envelope`).
public protocol SentryEnvelopeTransport: Sendable {
    /// Sends a Sentry Envelope payload to `url` with `X-Sentry-Auth` and returns the HTTP status code.
    func postEnvelope(
        _ body: Data,
        to url: URL,
        sentryAuthHeader: String,
        timeoutSeconds: Int
    ) async throws -> Int
}

// MARK: - Platform Transports

#if !os(WASI)

#if os(macOS)
/// macOS ephemeral `URLSession` transport (zero cookies, zero disk cache).
public struct URLSessionSentryEnvelopeTransport: SentryEnvelopeTransport, Sendable {
    public init() {}

    public func postEnvelope(
        _ body: Data,
        to url: URL,
        sentryAuthHeader: String,
        timeoutSeconds: Int
    ) async throws -> Int {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = TimeInterval(timeoutSeconds)
        config.timeoutIntervalForResource = TimeInterval(timeoutSeconds)

        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-sentry-envelope", forHTTPHeaderField: "Content-Type")
        request.setValue(sentryAuthHeader, forHTTPHeaderField: "X-Sentry-Auth")
        request.setValue("AfterTalk", forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw CrashReportingError.invalidResponse("Non-HTTP response from Sentry ingest.")
        }
        return httpResponse.statusCode
    }
}
#endif

#if os(Linux)
/// Linux SwiftNIO + NIOSSL HTTP/HTTPS POST transport so release binaries compiled with
/// `--static-swift-stdlib` require zero `libcurl` / `FoundationNetworking` runtime libraries.
public struct NIOSentryEnvelopeTransport: SentryEnvelopeTransport, Sendable {
    public init() {}

    public func postEnvelope(
        _ body: Data,
        to url: URL,
        sentryAuthHeader: String,
        timeoutSeconds: Int
    ) async throws -> Int {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else {
            throw CrashReportingError.invalidDSN("Invalid Sentry envelope URL: \(url.absoluteString)")
        }

        let isHTTPS = (scheme == "https")
        let port = url.port ?? (isHTTPS ? 443 : 80)

        let requestURI: String = {
            var uri = url.path.isEmpty ? "/" : url.path
            if url.absoluteString.hasSuffix("/"), !uri.hasSuffix("/") {
                uri += "/"
            }
            if let query = url.query, !query.isEmpty {
                uri += "?\(query)"
            }
            return uri
        }()

        let hostHeader: String
        if let explicitPort = url.port, explicitPort != (isHTTPS ? 443 : 80) {
            hostHeader = "\(host):\(explicitPort)"
        } else {
            hostHeader = host
        }

        let sslContext: NIOSSLContext?
        if isHTTPS {
            let tlsConfig = TLSConfiguration.makeClientConfiguration()
            sslContext = try NIOSSLContext(configuration: tlsConfig)
        } else {
            sslContext = nil
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let responsePromise = group.next().makePromise(of: Int.self)

        // RFC 6066 §3 forbids IP literals in TLS SNI hostnames.
        let sniHost: String? = Self.isIPLiteral(host) ? nil : host

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(Int64(max(1, timeoutSeconds))))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let sslContext {
                        let sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHost
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSentryEnvelopeHandler(
                            uri: requestURI,
                            hostHeader: hostHeader,
                            sentryAuthHeader: sentryAuthHeader,
                            body: body,
                            promise: responsePromise
                        )
                    )
                }
            }

        do {
            let channel = try await bootstrap.connect(host: host, port: port).get()
            let timeoutTask = channel.eventLoop.scheduleTask(in: .seconds(Int64(max(1, timeoutSeconds)))) {
                responsePromise.fail(CrashReportingError.transportError("Sentry envelope upload timed out."))
                channel.close(promise: nil)
            }
            let statusCode: Int
            do {
                statusCode = try await responsePromise.futureResult.get()
            } catch {
                timeoutTask.cancel()
                try? await channel.close().get()
                throw error
            }
            timeoutTask.cancel()
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            return statusCode
        } catch {
            responsePromise.fail(error)
            try? await group.shutdownGracefully()
            if let crashError = error as? CrashReportingError {
                throw crashError
            }
            throw CrashReportingError.transportError(error.localizedDescription)
        }
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        var addr4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            return true
        }
        var addr6 = in6_addr()
        let stripped = host.hasPrefix("[") && host.hasSuffix("]")
            ? String(host.dropFirst().dropLast())
            : host
        if stripped.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            return true
        }
        return false
    }
}

private final class NIOSentryEnvelopeHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let uri: String
    private let hostHeader: String
    private let sentryAuthHeader: String
    private let body: Data
    private let promise: EventLoopPromise<Int>
    private var statusCode: Int?
    private var completed = false

    init(
        uri: String,
        hostHeader: String,
        sentryAuthHeader: String,
        body: Data,
        promise: EventLoopPromise<Int>
    ) {
        self.uri = uri
        self.hostHeader = hostHeader
        self.sentryAuthHeader = sentryAuthHeader
        self.body = body
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: hostHeader)
        headers.add(name: "Content-Type", value: "application/x-sentry-envelope")
        headers.add(name: "X-Sentry-Auth", value: sentryAuthHeader)
        headers.add(name: "Content-Length", value: "\(body.count)")
        headers.add(name: "User-Agent", value: "AfterTalk")
        headers.add(name: "Connection", value: "close")

        let head = HTTPRequestHead(
            version: .http1_1,
            method: .POST,
            uri: uri,
            headers: headers
        )
        context.write(wrapOutboundOut(.head(head)), promise: nil)

        var buffer = context.channel.allocator.buffer(capacity: body.count)
        buffer.writeBytes(body)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let responseHead):
            statusCode = Int(responseHead.status.code)
        case .body:
            break
        case .end:
            finish(with: statusCode.map(Result.success) ?? .failure(
                CrashReportingError.invalidResponse("Sentry response ended without HTTP status head.")
            ))
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(with: .failure(CrashReportingError.transportError(error.localizedDescription)))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            if let statusCode {
                finish(with: .success(statusCode))
            } else {
                finish(with: .failure(CrashReportingError.transportError("Connection closed before HTTP response.")))
            }
        }
    }

    private func finish(with result: Result<Int, any Error>) {
        guard !completed else { return }
        completed = true
        promise.completeWith(result)
    }
}
#endif

#endif // !os(WASI)

// MARK: - Pending Crash Uploader (Linux Next-Launch Processor)

/// Summary returned by ``PendingCrashUploader/uploadPendingCrashes(now:files:)``.
public struct PendingCrashUploadSummary: Sendable, Equatable {
    public let uploaded: Int
    public let deletedExpired: Int
    public let deletedCorrupt: Int
    public let deletedPermanentError: Int
    public let retried: Int
    public let deletedMaxRetries: Int

    public init(
        uploaded: Int = 0,
        deletedExpired: Int = 0,
        deletedCorrupt: Int = 0,
        deletedPermanentError: Int = 0,
        retried: Int = 0,
        deletedMaxRetries: Int = 0
    ) {
        self.uploaded = uploaded
        self.deletedExpired = deletedExpired
        self.deletedCorrupt = deletedCorrupt
        self.deletedPermanentError = deletedPermanentError
        self.retried = retried
        self.deletedMaxRetries = deletedMaxRetries
    }
}

/// Processes pending `.crash` files written by the async-signal-safe POSIX signal handler,
/// sanitizes them with ``CrashReportSanitizer``, serializes Sentry Envelopes, and POSTs them
/// to the configured Sentry/GlitchTip DSN with bounded retries and age-based expiration.
public actor PendingCrashUploader {
    private let crashDirectory: URL
    private let dsn: SentryDSN
    private let environment: String
    private let timeoutSeconds: Int
    private let maxAgeSeconds: TimeInterval
    private let maxRetries: Int
    private let maxFilesPerRun: Int
    private let transport: (any SentryEnvelopeTransport)?
    private let logger = Logger(label: "com.codebutler.aftertalk.crash.uploader")

    public init(
        crashDirectory: URL,
        dsn: SentryDSN,
        environment: String,
        timeoutSeconds: Int = 10,
        maxAgeSeconds: TimeInterval = 7 * 24 * 60 * 60,
        maxRetries: Int = 3,
        maxFilesPerRun: Int = 10,
        transport: (any SentryEnvelopeTransport)? = nil
    ) {
        self.crashDirectory = crashDirectory
        self.dsn = dsn
        self.environment = environment
        self.timeoutSeconds = max(1, timeoutSeconds)
        self.maxAgeSeconds = max(60, maxAgeSeconds)
        self.maxRetries = max(1, maxRetries)
        self.maxFilesPerRun = max(1, maxFilesPerRun)
        if let transport {
            self.transport = transport
        } else {
            #if os(macOS)
            self.transport = URLSessionSentryEnvelopeTransport()
            #elseif os(Linux)
            self.transport = NIOSentryEnvelopeTransport()
            #else
            self.transport = nil
            #endif
        }
    }

    /// Lists the `*.crash` files in `crashDirectory` right now, oldest name first.
    ///
    /// ``CrashReportingService`` calls this before it installs the signal handler, so the list
    /// holds only reports from earlier crashes and never one the current process is writing.
    public static func pendingCrashFiles(in crashDirectory: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: crashDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return entries
            .filter { $0.pathExtension == "crash" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Scrubs and uploads valid `*.crash` files, and cleans up uploaded, expired, corrupt, or
    /// retry-exhausted ones.
    ///
    /// - Parameters:
    ///   - now: Reference time for age-based expiration.
    ///   - files: The files to process, from ``pendingCrashFiles(in:)``. `nil` scans
    ///     `crashDirectory` at the time of the call.
    @discardableResult
    public func uploadPendingCrashes(now: Date = Date(), files: [URL]? = nil) async -> PendingCrashUploadSummary {
        guard let transport else {
            return PendingCrashUploadSummary()
        }

        let crashFiles = (files ?? Self.pendingCrashFiles(in: crashDirectory)).prefix(maxFilesPerRun)

        var uploaded = 0
        var deletedExpired = 0
        var deletedCorrupt = 0
        var deletedPermanentError = 0
        var retried = 0
        var deletedMaxRetries = 0

        let endpointURL = dsn.envelopeEndpointURL
        let authHeader = dsn.authHeader()

        for fileURL in crashFiles {
            // 1. Check age based on filesystem mtime first.
            if let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
               let modifiedAt = values.contentModificationDate,
               now.timeIntervalSince(modifiedAt) > maxAgeSeconds {
                removeCrashAndSidecar(fileURL)
                deletedExpired += 1
                continue
            }

            // 2. Read & parse pending crash file.
            guard let contents = try? String(contentsOf: fileURL, encoding: .utf8),
                  let parsed = try? PendingCrashReport.parse(contents) else {
                removeCrashAndSidecar(fileURL)
                deletedCorrupt += 1
                continue
            }

            // Also check internal crash timestamp age (e.g., if file was copied with new mtime).
            if now.timeIntervalSince(parsed.timestamp) > maxAgeSeconds {
                removeCrashAndSidecar(fileURL)
                deletedExpired += 1
                continue
            }

            // 3. Build sanitized Sentry Event & Envelope.
            let event = parsed.toSanitizedSentryEvent(environment: environment)
            let envelopeData: Data
            do {
                envelopeData = try SentryEnvelope.encode(event: event, dsn: dsn, sentAt: now)
            } catch {
                logger.debug("Failed to encode Sentry envelope: \(error.localizedDescription)")
                removeCrashAndSidecar(fileURL)
                deletedCorrupt += 1
                continue
            }

            // 4. POST envelope over HTTPS.
            do {
                let statusCode = try await transport.postEnvelope(
                    envelopeData,
                    to: endpointURL,
                    sentryAuthHeader: authHeader,
                    timeoutSeconds: timeoutSeconds
                )
                if (200...299).contains(statusCode) {
                    logger.debug("Uploaded pending crash report (HTTP \(statusCode))")
                    removeCrashAndSidecar(fileURL)
                    uploaded += 1
                } else if (400...499).contains(statusCode) && statusCode != 429 {
                    // Permanent client/schema/auth rejection: drop rather than looping forever.
                    logger.debug("Sentry rejected crash report with HTTP \(statusCode); discarding.")
                    removeCrashAndSidecar(fileURL)
                    deletedPermanentError += 1
                } else {
                    // Transient rate limit (429) or server error (5xx): bounded retry.
                    if recordFailureAndShouldDiscard(fileURL) {
                        deletedMaxRetries += 1
                    } else {
                        retried += 1
                    }
                }
            } catch {
                logger.debug("Pending crash upload failed: \(error.localizedDescription)")
                if recordFailureAndShouldDiscard(fileURL) {
                    deletedMaxRetries += 1
                } else {
                    retried += 1
                }
            }
        }

        return PendingCrashUploadSummary(
            uploaded: uploaded,
            deletedExpired: deletedExpired,
            deletedCorrupt: deletedCorrupt,
            deletedPermanentError: deletedPermanentError,
            retried: retried,
            deletedMaxRetries: deletedMaxRetries
        )
    }

    private func retrySidecarURL(for crashFile: URL) -> URL {
        crashFile.appendingPathExtension("retries")
    }

    private func removeCrashAndSidecar(_ crashFile: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: crashFile)
        try? fm.removeItem(at: retrySidecarURL(for: crashFile))
    }

    /// Increments the retry counter for `crashFile`. Deletes both files and returns `true`
    /// once attempts reach `maxRetries`.
    private func recordFailureAndShouldDiscard(_ crashFile: URL) -> Bool {
        let sidecar = retrySidecarURL(for: crashFile)
        let currentCount = (try? String(contentsOf: sidecar, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let nextCount = currentCount + 1
        if nextCount >= maxRetries {
            removeCrashAndSidecar(crashFile)
            return true
        }
        try? "\(nextCount)".write(to: sidecar, atomically: true, encoding: .utf8)
        return false
    }
}
