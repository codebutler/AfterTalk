// SentryEnvelopeTransport.swift
// CrashReporting
//
// Cross-platform HTTP/HTTPS transport for Sentry Envelopes and pending Linux crash
// file upload processor with bounded retries and age-based expiration.

public import Foundation
import Logging
#if os(Linux)
import Glibc
import OneShotHTTP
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
/// Sends crash reports on Linux.
///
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
        do {
            return try await OneShotHTTPClient.send(
                .post, to: url,
                headers: [
                    ("Content-Type", "application/x-sentry-envelope"),
                    ("X-Sentry-Auth", sentryAuthHeader),
                ],
                body: body, timeoutSeconds: timeoutSeconds, responseBody: .discard
            ).status
        } catch .invalidURL(let url) {
            throw CrashReportingError.invalidDSN("Invalid Sentry envelope URL: \(url)")
        } catch {
            throw CrashReportingError.transportError(error.localizedDescription)
        }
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

/// Sends the crash reports that earlier runs have left.
///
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
            // Crash reports were turned off. The files stay until they are turned on again, or get too old.
            if Task.isCancelled { break }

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
                // Not the fault of the report, so it doesn't count as a failed try.
                if Task.isCancelled { break }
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
