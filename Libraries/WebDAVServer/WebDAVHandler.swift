// WebDAVHandler.swift
// WebDAVServer
//
// Handles WebDAV HTTP requests - RFC 4918 compliant

import Foundation
import NIOCore
import NIOHTTP1
import Logging
import AFPProtocol

/// Response from WebDAV handler
struct WebDAVResponse: Sendable {
    let status: HTTPResponseStatus
    let headers: [(String, String)]
    let body: ByteBuffer?

    init(status: HTTPResponseStatus, headers: [(String, String)] = [], body: ByteBuffer? = nil) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func ok(body: ByteBuffer? = nil, contentType: String = "application/octet-stream") -> WebDAVResponse {
        var headers: [(String, String)] = []
        if body != nil {
            headers.append(("Content-Type", contentType))
        }
        return WebDAVResponse(status: .ok, headers: headers, body: body)
    }

    static func created() -> WebDAVResponse {
        WebDAVResponse(status: .created)
    }

    static func noContent() -> WebDAVResponse {
        WebDAVResponse(status: .noContent)
    }

    static func multiStatus(body: ByteBuffer) -> WebDAVResponse {
        WebDAVResponse(
            status: .init(statusCode: 207, reasonPhrase: "Multi-Status"),
            headers: [("Content-Type", "application/xml; charset=utf-8")],
            body: body
        )
    }

    static func notFound() -> WebDAVResponse {
        WebDAVResponse(status: .notFound)
    }

    static func methodNotAllowed() -> WebDAVResponse {
        WebDAVResponse(status: .methodNotAllowed)
    }

    static func conflict() -> WebDAVResponse {
        WebDAVResponse(status: .conflict)
    }

    static func preconditionFailed() -> WebDAVResponse {
        WebDAVResponse(status: .preconditionFailed)
    }

    static func rangeNotSatisfiable(totalSize: Int) -> WebDAVResponse {
        WebDAVResponse(
            status: .rangeNotSatisfiable,
            headers: [("Content-Range", "bytes */\(totalSize)")]
        )
    }

    static func insufficientStorage() -> WebDAVResponse {
        WebDAVResponse(status: .init(statusCode: 507, reasonPhrase: "Insufficient Storage"))
    }

    static func payloadTooLarge() -> WebDAVResponse {
        WebDAVResponse(status: .payloadTooLarge)
    }

    /// Build RFC 4918 423 Locked error body citing locked resource HREFs (NEVER leaking lock tokens!)
    static func locked(lockedHrefs: [String]) -> WebDAVResponse {
        let hrefsXML = lockedHrefs.map { href in
            let escaped = href
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            return "<D:href>\(escaped)</D:href>"
        }.joined()
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:error xmlns:D="DAV:">
            <D:lock-token-submitted>
                \(hrefsXML)
            </D:lock-token-submitted>
        </D:error>
        """
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return WebDAVResponse(
            status: .init(statusCode: 423, reasonPhrase: "Locked"),
            headers: [("Content-Type", "application/xml; charset=utf-8")],
            body: buffer
        )
    }

    static func failedDependency() -> WebDAVResponse {
        WebDAVResponse(status: .init(statusCode: 424, reasonPhrase: "Failed Dependency"))
    }

    static func internalServerError() -> WebDAVResponse {
        WebDAVResponse(status: .internalServerError)
    }

    static func unauthorized(realm: String) -> WebDAVResponse {
        WebDAVResponse(
            status: .unauthorized,
            headers: [("WWW-Authenticate", "Basic realm=\"\(realm)\"")]
        )
    }

    static func badRequest(message: String? = nil) -> WebDAVResponse {
        if let msg = message {
            var buffer = ByteBuffer()
            buffer.writeString(msg)
            return WebDAVResponse(status: .badRequest, body: buffer)
        }
        return WebDAVResponse(status: .badRequest)
    }

    static func unsupportedMediaType() -> WebDAVResponse {
        WebDAVResponse(status: .unsupportedMediaType)
    }

    static func badGateway() -> WebDAVResponse {
        WebDAVResponse(status: .badGateway)
    }

    static func forbidden(precondition: String? = nil) -> WebDAVResponse {
        if let cond = precondition {
            let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <D:error xmlns:D="DAV:">
                <D:\(cond)/>
            </D:error>
            """
            var buffer = ByteBuffer()
            buffer.writeString(xml)
            return WebDAVResponse(
                status: .forbidden,
                headers: [("Content-Type", "application/xml; charset=utf-8")],
                body: buffer
            )
        }
        return WebDAVResponse(status: .forbidden)
    }
}

/// Handles WebDAV requests
actor WebDAVHandler {
    private let logger = Logger(label: "com.codebutler.aftertalk.webdav.handler")
    private let backend: WebDAVBackend
    private let lockManager: WebDAVLockManager
    private let propertyManager = WebDAVPropertyManager()
    private let serverHost: String

    // Reusable formatters isolated to this actor (avoids per-entry DateFormatter allocation)
    private let httpDateFormatter: DateFormatter
    private let iso8601Formatter: ISO8601DateFormatter

    init(
        backend: WebDAVBackend,
        serverHost: String = "localhost",
        lockManager: WebDAVLockManager = WebDAVLockManager()
    ) {
        self.backend = backend
        self.serverHost = serverHost
        self.lockManager = lockManager

        let httpFmt = DateFormatter()
        httpFmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        httpFmt.timeZone = TimeZone(identifier: "GMT")
        httpFmt.locale = Locale(identifier: "en_US_POSIX")
        self.httpDateFormatter = httpFmt

        let isoFmt = ISO8601DateFormatter()
        isoFmt.formatOptions = [.withInternetDateTime]
        self.iso8601Formatter = isoFmt
    }

    func handle(request: HTTPRequestHead, body: ByteBuffer) async -> WebDAVResponse {
        // Canonicalize & validate path (splits before percent-decoding; rejects %00, ., .., %2F)
        let path: String
        do {
            path = try WebDAVPath.canonicalizeURI(request.uri)
        } catch {
            return .badRequest(message: "Invalid request path")
        }

        logger.info("\(request.method.rawValue) \(path)")

        // Authenticate FIRST before any filesystem probing or metadata filtering
        guard let credentials = extractBasicAuth(from: request) else {
            return .unauthorized(realm: "AfterTalk AFP")
        }

        do {
            try await backend.ensureConnected(username: credentials.username, password: credentials.password)

            // Filter macOS metadata probes AFTER authentication
            if isMacOSMetadataPath(path) {
                logger.debug("Filtered macOS metadata: \(path)")
                return .notFound()
            }

            let rawPathPart = request.uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? request.uri
            let hadTrailingSlash = rawPathPart.hasSuffix("/")

            switch request.method.rawValue {
            case "OPTIONS":
                return handleOptions(path: path)

            case "GET":
                return try await handleGet(path: path, request: request, hadTrailingSlash: hadTrailingSlash)

            case "HEAD":
                return try await handleHead(path: path, hadTrailingSlash: hadTrailingSlash)

            case "PUT":
                if let response = await checkLockForWrite(path: path, request: request) { return response }
                return try await handlePut(path: path, body: body)

            case "DELETE":
                if let response = await checkLockForWrite(path: path, request: request, includeDescendants: true) {
                    return response
                }
                let response = try await handleDelete(path: path)
                await propertyManager.removeAllProperties(path: path)
                await lockManager.removeLocksUnder(path: path)
                return response

            case "MKCOL":
                if let response = await checkLockForWrite(path: path, request: request) { return response }
                return try await handleMkcol(path: path, body: body)

            case "COPY":
                let destination = request.headers.first(name: "Destination")
                let overwrite = request.headers.first(name: "Overwrite")?.uppercased() != "F"
                let depth = parseDepth(request.headers.first(name: "Depth"))
                if let destValidation = validateDestination(destination, request: request) {
                    return destValidation
                }
                guard let destPath = parseDestinationPath(destination) else {
                    return .badRequest(message: "Missing or invalid Destination header")
                }
                if destPath.caseInsensitiveCompare(path) == .orderedSame {
                    return .forbidden()
                }
                if let response = await checkLockForWrite(path: destPath, request: request, includeDescendants: true) {
                    return response
                }
                return try await handleCopy(path: path, destPath: destPath, overwrite: overwrite, depth: depth)

            case "MOVE":
                let destination = request.headers.first(name: "Destination")
                let overwrite = request.headers.first(name: "Overwrite")?.uppercased() != "F"
                if let destValidation = validateDestination(destination, request: request) {
                    return destValidation
                }
                guard let destPath = parseDestinationPath(destination) else {
                    return .badRequest(message: "Missing or invalid Destination header")
                }
                if destPath == path {
                    return .forbidden()
                }
                if let response = await checkLockForWrite(path: path, request: request, includeDescendants: true) {
                    return response
                }
                if let response = await checkLockForWrite(path: destPath, request: request, includeDescendants: true) {
                    return response
                }
                let response = try await handleMove(path: path, destPath: destPath, overwrite: overwrite)
                await propertyManager.moveProperties(from: path, to: destPath)
                await lockManager.removeLocksUnder(path: path)
                return response

            case "PROPFIND":
                let depth = parseDepth(request.headers.first(name: "Depth"))
                return try await handlePropfind(path: path, depth: depth, body: body)

            case "PROPPATCH":
                if let response = await checkLockForWrite(path: path, request: request) { return response }
                return try await handleProppatch(path: path, body: body)

            case "LOCK":
                let depth = parseLockDepth(request.headers.first(name: "Depth"))
                let timeout = parseTimeout(request.headers.first(name: "Timeout"))
                return await handleLock(path: path, body: body, depth: depth, timeout: timeout, request: request)

            case "UNLOCK":
                let lockToken = parseLockToken(request.headers.first(name: "Lock-Token"))
                return await handleUnlock(path: path, lockToken: lockToken)

            default:
                return .methodNotAllowed()
            }
        } catch WebDAVError.notFound {
            return .notFound()
        } catch WebDAVError.methodNotAllowed {
            return .methodNotAllowed()
        } catch WebDAVError.conflict {
            return .conflict()
        } catch WebDAVError.preconditionFailed {
            return .preconditionFailed()
        } catch WebDAVError.insufficientStorage {
            return .insufficientStorage()
        } catch WebDAVError.locked {
            return .locked(lockedHrefs: [urlEncodePath(path)])
        } catch WebDAVError.badRequest {
            return .badRequest()
        } catch WebDAVError.forbidden {
            return .forbidden()
        } catch WebDAVError.unauthorized {
            return .unauthorized(realm: "AfterTalk AFP")
        } catch WebDAVError.payloadTooLarge {
            return .payloadTooLarge()
        } catch let error as AFPError {
            return mapAFPError(error, path: path)
        } catch {
            logger.error("WebDAV error: \(error)")
            return .internalServerError()
        }
    }

    private func mapAFPError(_ error: AFPError, path: String) -> WebDAVResponse {
        switch error {
        case .afpError(let code, _):
            switch AFPResultCode(rawValue: code) {
            case .objectNotFound, .itemNotFound, .dirNotFound, .idNotFound:
                return .notFound()
            case .accessDenied, .volLocked, .objectLocked, .cantMove, .cantRename:
                return .forbidden()
            case .userNotAuth, .authContinue:
                return .unauthorized(realm: "AfterTalk AFP")
            case .objectExists, .idExists:
                return .methodNotAllowed()
            case .dirNotEmpty:
                return .conflict()
            case .diskFull:
                return .insufficientStorage()
            case .fileBusy, .denyConflict, .lockErr, .rangeOverlap:
                return .locked(lockedHrefs: [urlEncodePath(path)])
            case .paramErr, .bitmapErr, .objectTypeErr:
                return .badRequest()
            case .sessClsd, .serverGoingDown, .noServer:
                return .badGateway()
            default:
                logger.error("AFP error: \(code)")
                return .internalServerError()
            }
        case .authenticationFailed:
            return .unauthorized(realm: "AfterTalk AFP")
        case .readOnlyMode:
            return .forbidden()
        case .notConnected, .connectionFailed:
            return .badGateway()
        default:
            logger.error("AFP error: \(error)")
            return .internalServerError()
        }
    }

    // MARK: - Lock Checking (RFC 4918 Section 10.4)

    /// Check if a write operation is allowed given the current lock state and `If` header.
    /// Also checks AppleDouble sidecars (`._foo`) against the real file path (`/dir/foo`).
    private func checkLockForWrite(
        path: String,
        request: HTTPRequestHead,
        includeDescendants: Bool = false
    ) async -> WebDAVResponse? {
        let ifHeader = request.headers.first(name: "If")
        let parsedIf = parseIfHeaderConditions(ifHeader, defaultPath: path)
        let submittedTokens = parsedIf.allTokens

        // Check lock on the target path itself
        let primaryResult = await lockManager.checkLockAccess(
            path: path,
            submittedTokens: submittedTokens,
            includeDescendants: includeDescendants
        )
        if case .locked(let locks) = primaryResult {
            // RFC 4918: Emit locked resource HREFs, NEVER the secret lock tokens!
            return .locked(lockedHrefs: locks.map { urlEncodePath($0.path) })
        }

        // Also check lock on the real file if writing to an AppleDouble sidecar (._foo)
        let davPath = WebDAVPath(path)
        if davPath.isAppleDouble {
            let realResult = await lockManager.checkLockAccess(
                path: davPath.realFilePath,
                submittedTokens: submittedTokens,
                includeDescendants: false
            )
            if case .locked(let locks) = realResult {
                return .locked(lockedHrefs: locks.map { urlEncodePath($0.path) })
            }
        }

        // If the client explicitly provided an `If` header with conditions, verify at least one clause holds
        if let clauses = parsedIf.clauses, !clauses.isEmpty {
            var anyClauseSatisfied = false
            for clause in clauses {
                var allTermsTrue = true
                for term in clause.terms {
                    let isLockedWithToken: Bool
                    if let lock = await lockManager.getLock(token: term.token) {
                        isLockedWithToken = lock.covers(normalizedPath: clause.targetPath)
                    } else {
                        isLockedWithToken = false
                    }
                    let termSatisfied = term.negated ? !isLockedWithToken : isLockedWithToken
                    if !termSatisfied {
                        allTermsTrue = false
                        break
                    }
                }
                if allTermsTrue {
                    anyClauseSatisfied = true
                    break
                }
            }
            if !anyClauseSatisfied {
                return .preconditionFailed()
            }
        }

        return nil
    }

    // MARK: - Method Handlers

    private func handleOptions(path: String) -> WebDAVResponse {
        WebDAVResponse(
            status: .ok,
            headers: [
                ("Allow", "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, COPY, MOVE, PROPFIND, PROPPATCH, LOCK, UNLOCK"),
                ("DAV", "1, 2"),
                ("MS-Author-Via", "DAV")
            ]
        )
    }

    private func handleGet(path: String, request: HTTPRequestHead, hadTrailingSlash: Bool) async throws -> WebDAVResponse {
        let rangeHeader = request.headers.first(name: "Range")
        let info = try await backend.getInfo(path: path)

        if info.isDirectory {
            var headers: [(String, String)] = []
            if !hadTrailingSlash && !path.hasSuffix("/") {
                headers.append(("Content-Location", urlEncodePath(path) + "/"))
            }
            let entries = try await backend.listProperties(path: path, depth: 1)
            let html = buildDirectoryListing(path: path, entries: entries)
            var buffer = ByteBuffer()
            buffer.writeString(html)
            headers.append(("Content-Type", "text/html; charset=utf-8"))
            headers.append(("Last-Modified", formatHTTPDate(info.modificationDate)))
            headers.append(("ETag", formatETag(info.etag)))
            return WebDAVResponse(status: .ok, headers: headers, body: buffer)
        }

        let contentType = "application/octet-stream"
        let totalSize = Int(clamping: info.size)

        // Handle Range request (RFC 7233)
        if let rangeHeader = rangeHeader {
            switch parseRangeHeader(rangeHeader, totalSize: totalSize) {
            case .valid(let start, let end):
                let rangeData = try await backend.readFileRange(path: path, start: start, end: end)
                var buffer = ByteBuffer()
                buffer.writeBytes(rangeData)

                let headers: [(String, String)] = [
                    ("Content-Type", contentType),
                    ("Content-Range", "bytes \(start)-\(end)/\(totalSize)"),
                    ("Accept-Ranges", "bytes"),
                    ("Last-Modified", formatHTTPDate(info.modificationDate)),
                    ("ETag", formatETag(info.etag))
                ]
                return WebDAVResponse(
                    status: .init(statusCode: 206, reasonPhrase: "Partial Content"),
                    headers: headers,
                    body: buffer
                )

            case .unsatisfiable:
                return .rangeNotSatisfiable(totalSize: totalSize)

            case .ignored:
                break
            }
        }

        // Redact sensitive headers (Authorization, Cookie, Proxy-Authorization) before logging
        if totalSize > 100_000 {
            let redactedHeaders = request.headers.map { name, value -> String in
                let lower = name.lowercased()
                if lower == "authorization" || lower == "proxy-authorization" || lower == "cookie" {
                    return "\(name): [REDACTED]"
                }
                return "\(name): \(value)"
            }.joined(separator: ", ")
            logger.debug("GET \(path) - large file (\(totalSize) bytes) Headers: \(redactedHeaders)")
        }

        let data = try await backend.readFile(path: path)
        var buffer = ByteBuffer()
        buffer.writeBytes(data)

        let headers: [(String, String)] = [
            ("Content-Type", contentType),
            ("Accept-Ranges", "bytes"),
            ("Last-Modified", formatHTTPDate(info.modificationDate)),
            ("ETag", formatETag(info.etag))
        ]

        return WebDAVResponse(status: .ok, headers: headers, body: buffer)
    }

    private enum RangeParseResult {
        case valid(start: Int, end: Int)
        case unsatisfiable
        case ignored
    }

    /// Parse HTTP Range header per RFC 9110 §14.1.2:
    /// - Syntactically invalid specs are `.ignored` (serve full 200 OK).
    /// - Syntactically valid but unsatisfiable specs return `.unsatisfiable` (416).
    private func parseRangeHeader(_ header: String, totalSize: Int) -> RangeParseResult {
        guard header.hasPrefix("bytes=") else { return .ignored }
        let rangeSpec = String(header.dropFirst("bytes=".count)).trimmingCharacters(in: .whitespaces)
        // Multi-range not supported; ignore and return full entity
        if rangeSpec.contains(",") { return .ignored }

        if rangeSpec.hasPrefix("-") {
            guard let suffix = Int(rangeSpec.dropFirst()), suffix >= 0 else { return .ignored }
            guard totalSize > 0, suffix > 0 else { return .unsatisfiable }
            let start = max(0, totalSize - suffix)
            return .valid(start: start, end: totalSize - 1)
        } else if rangeSpec.hasSuffix("-") {
            guard let start = Int(rangeSpec.dropLast()), start >= 0 else { return .ignored }
            guard totalSize > 0, start < totalSize else { return .unsatisfiable }
            return .valid(start: start, end: totalSize - 1)
        } else if rangeSpec.contains("-") {
            let parts = rangeSpec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let start = Int(parts[0]),
                  let end = Int(parts[1]),
                  start >= 0,
                  end >= 0 else { return .ignored }
            guard totalSize > 0, start <= end, start < totalSize else { return .unsatisfiable }
            return .valid(start: start, end: min(end, totalSize - 1))
        }

        return .ignored
    }

    private func handleHead(path: String, hadTrailingSlash: Bool) async throws -> WebDAVResponse {
        let info = try await backend.getInfo(path: path)
        var headers = [
            ("Content-Length", "\(info.size)"),
            ("Content-Type", info.isDirectory ? "httpd/unix-directory" : "application/octet-stream"),
            ("Last-Modified", formatHTTPDate(info.modificationDate)),
            ("ETag", formatETag(info.etag)),
            ("Accept-Ranges", "bytes")
        ]

        if info.isDirectory && !hadTrailingSlash && !path.hasSuffix("/") {
            headers.append(("Content-Location", urlEncodePath(path) + "/"))
        }

        return WebDAVResponse(status: .ok, headers: headers)
    }

    private func handlePut(path: String, body: ByteBuffer) async throws -> WebDAVResponse {
        let data = Data(body.readableBytesView)
        let created = try await backend.writeFile(path: path, data: data)
        return created ? .created() : .noContent()
    }

    private func handleDelete(path: String) async throws -> WebDAVResponse {
        try await backend.delete(path: path)
        return .noContent()
    }

    private func handleMkcol(path: String, body: ByteBuffer) async throws -> WebDAVResponse {
        if body.readableBytes > 0 {
            return .unsupportedMediaType()
        }
        try await backend.createDirectory(path: path)
        return .created()
    }

    private func handleCopy(path: String, destPath: String, overwrite: Bool, depth: Int) async throws -> WebDAVResponse {
        let sourceInfo = try await backend.getInfo(path: path)
        if sourceInfo.isDirectory && depth == 0 {
            let created = try await backend.createDirectoryIfNotExists(path: destPath, overwrite: overwrite)
            await propertyManager.copyProperties(from: path, to: destPath)
            return created ? .created() : .noContent()
        }

        let created = try await backend.copy(from: path, to: destPath, overwrite: overwrite)
        await propertyManager.copyProperties(from: path, to: destPath)
        return created ? .created() : .noContent()
    }

    private func handleMove(path: String, destPath: String, overwrite: Bool) async throws -> WebDAVResponse {
        let created = try await backend.move(from: path, to: destPath, overwrite: overwrite)
        return created ? .created() : .noContent()
    }

    private func handlePropfind(path: String, depth: Int, body: ByteBuffer) async throws -> WebDAVResponse {
        let bodyData = Data(body.readableBytesView)
        let propfindRequest: PropfindRequest
        if bodyData.isEmpty {
            propfindRequest = .allprop(include: [])
        } else if let parsed = PropfindRequestParser.parse(bodyData) {
            propfindRequest = parsed
        } else {
            return .badRequest(message: "Malformed PROPFIND XML body")
        }

        let entries = try await backend.listProperties(path: path, depth: depth)
        let xml = await buildPropfindResponse(entries: entries, request: propfindRequest)
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return .multiStatus(body: buffer)
    }

    private func handleProppatch(path: String, body: ByteBuffer) async throws -> WebDAVResponse {
        guard let instructions = ProppatchRequestParser.parse(Data(body.readableBytesView)) else {
            return .badRequest(message: "Invalid PROPPATCH request body")
        }

        _ = try await backend.getInfo(path: path)

        // Snapshot dead properties for genuine atomic rollback (RFC 4918 Section 9.2)
        let originalSnapshot = await propertyManager.snapshot(path: path)

        // Pre-validate protected properties before touching backend xattrs
        var propResults: [(WebDAVPropertyName, HTTPResponseStatus, String?)] = []
        var hasError = false

        for instruction in instructions {
            switch instruction {
            case .set(let name, _), .remove(let name):
                if name.isProtected {
                    hasError = true
                }
            }
        }

        if hasError {
            for instruction in instructions {
                let name: WebDAVPropertyName
                switch instruction {
                case .set(let n, _): name = n
                case .remove(let n): name = n
                }
                if name.isProtected {
                    propResults.append((name, .forbidden, "cannot-modify-protected-property"))
                } else {
                    propResults.append((name, .init(statusCode: 424, reasonPhrase: "Failed Dependency"), nil))
                }
            }
        } else {
            for instruction in instructions {
                switch instruction {
                case .set(let name, let value):
                    if name.isAppleExtendedAttribute {
                        do {
                            let data = decodeApplePropertyValue(value)
                            try await backend.setAppleExtendedAttribute(path: path, name: name.localName, value: data)
                            propResults.append((name, .ok, nil))
                        } catch {
                            logger.warning("Failed to set Apple xattr \(name.localName): \(error)")
                            propResults.append((name, .conflict, nil))
                            hasError = true
                        }
                    } else {
                        do {
                            try await propertyManager.setProperty(path: path, name: name, value: value)
                            propResults.append((name, .ok, nil))
                        } catch {
                            propResults.append((name, .conflict, nil))
                            hasError = true
                        }
                    }
                case .remove(let name):
                    do {
                        try await propertyManager.removeProperty(path: path, name: name)
                        propResults.append((name, .ok, nil))
                    } catch {
                        propResults.append((name, .conflict, nil))
                        hasError = true
                    }
                }
            }

            if hasError {
                // Roll back all dead-property mutations atomically
                await propertyManager.restore(path: path, snapshot: originalSnapshot)
                propResults = propResults.map { result in
                    if result.1 == .ok {
                        return (result.0, .init(statusCode: 424, reasonPhrase: "Failed Dependency"), nil)
                    }
                    return result
                }
            }
        }

        let xml = buildProppatchResponse(path: path, results: propResults)
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return .multiStatus(body: buffer)
    }

    private func handleLock(
        path: String,
        body: ByteBuffer,
        depth: WebDAVLock.LockDepth,
        timeout: TimeInterval?,
        request: HTTPRequestHead
    ) async -> WebDAVResponse {
        let bodyData = Data(body.readableBytesView)

        // Lock refresh (empty body + If header with token, enforcing path binding)
        if bodyData.isEmpty {
            let parsedIf = parseIfHeaderConditions(request.headers.first(name: "If"), defaultPath: path)
            guard let token = parsedIf.allTokens.first else {
                return .badRequest(message: "LOCK refresh requires If header with lock token")
            }

            do {
                let refreshedLock = try await lockManager.refreshLock(token: token, path: path, timeout: timeout)
                return buildLockResponse(lock: refreshedLock, created: false)
            } catch WebDAVLockManager.LockError.notFound, WebDAVLockManager.LockError.pathMismatch {
                return .preconditionFailed()
            } catch {
                return .internalServerError()
            }
        }

        guard let lockInfo = LockRequestParser.parse(bodyData) else {
            return .badRequest(message: "Invalid LOCK request body")
        }

        // Check if resource exists; per RFC 4918 Section 7.3, LOCK on unmapped URL creates an empty resource
        var resourceExists = true
        do {
            _ = try await backend.getInfo(path: path)
        } catch WebDAVError.notFound {
            resourceExists = false
        } catch let error as AFPError {
            if error.isNotFound {
                resourceExists = false
            } else {
                return mapAFPError(error, path: path)
            }
        } catch {
            resourceExists = false
        }

        do {
            let lock = try await lockManager.createLock(
                path: path,
                owner: lockInfo.owner,
                depth: depth,
                scope: lockInfo.scope,
                timeout: timeout
            )

            if !resourceExists {
                // Attempt to create the empty locked resource; if parent doesn't exist, roll back lock and return 409
                do {
                    _ = try await backend.writeFile(path: path, data: Data())
                } catch WebDAVError.notFound, WebDAVError.conflict {
                    try? await lockManager.unlock(token: lock.token)
                    return .conflict()
                } catch WebDAVError.forbidden {
                    try? await lockManager.unlock(token: lock.token)
                    return .forbidden()
                } catch {
                    // For simple mock backends that allow locking virtual paths without parent creation, keep the lock
                    logger.debug("LOCK on non-existent path '\(path)' did not materialize empty file: \(error)")
                }
            }

            return buildLockResponse(lock: lock, created: !resourceExists)
        } catch WebDAVLockManager.LockError.conflict(let existingPath, _) {
            return .locked(lockedHrefs: [urlEncodePath(existingPath)])
        } catch WebDAVLockManager.LockError.capacityExceeded {
            return .insufficientStorage()
        } catch {
            return .internalServerError()
        }
    }

    private func buildLockResponse(lock: WebDAVLock, created: Bool) -> WebDAVResponse {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:prop xmlns:D="DAV:">
            <D:lockdiscovery>
                \(lock.buildActiveLockXML(serverHost: serverHost))
            </D:lockdiscovery>
        </D:prop>
        """
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return WebDAVResponse(
            status: created ? .created : .ok,
            headers: [
                ("Content-Type", "application/xml; charset=utf-8"),
                ("Lock-Token", "<\(lock.token)>")
            ],
            body: buffer
        )
    }

    private func handleUnlock(path: String, lockToken: String?) async -> WebDAVResponse {
        guard let token = lockToken else {
            return .badRequest(message: "Missing Lock-Token header")
        }

        do {
            try await lockManager.unlock(token: token, path: path)
            return .noContent()
        } catch WebDAVLockManager.LockError.notFound, WebDAVLockManager.LockError.pathMismatch {
            return .conflict()
        } catch {
            return .internalServerError()
        }
    }

    // MARK: - Helpers

    /// Filter macOS-specific Finder probe files that cannot exist on Classic Mac.
    /// NOTE: `Contents`/`MacOS` filtering is strictly scoped to paths inside a `.app` bundle!
    private func isMacOSMetadataPath(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let filename = components.last else { return false }

        let macOSSystemFiles: Set<String> = [
            ".DS_Store",
            ".hidden",
            ".VolumeIcon.icns",
            ".com.apple.timemachine.donotpresent",
            ".Spotlight-V100",
            ".metadata_never_index",
            ".metadata_never_index_unless_rootfs",
            ".metadata_direct_scope_only",
            ".ql_disablethumbnails",
            ".ql_disablecache",
            ".Trashes",
            ".fseventsd",
            ".TemporaryItems",
        ]

        if macOSSystemFiles.contains(filename) {
            return true
        }

        if components.count == 1 && filename.hasPrefix("._") {
            return true
        }

        // Only filter Contents / MacOS inside an actual .app bundle path (never normal folders!)
        if (filename == "Contents" || filename == "MacOS") &&
           components.dropLast().contains(where: { $0.lowercased().hasSuffix(".app") }) {
            return true
        }

        return false
    }

    private struct BasicAuthCredentials {
        let username: String
        let password: String
    }

    private func extractBasicAuth(from request: HTTPRequestHead) -> BasicAuthCredentials? {
        guard let authHeader = request.headers.first(name: "Authorization") else {
            return nil
        }
        guard authHeader.count >= 6,
              authHeader.prefix(6).caseInsensitiveCompare("Basic ") == .orderedSame else {
            return nil
        }

        let base64 = String(authHeader.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8),
              let colonIndex = decoded.firstIndex(of: ":") else {
            return nil
        }

        let username = String(decoded[..<colonIndex])
        let password = String(decoded[decoded.index(after: colonIndex)...])
        return BasicAuthCredentials(username: username, password: password)
    }

    private func parseDepth(_ header: String?) -> Int {
        switch header?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "0": return 0
        case "1": return 1
        default: return Int.max
        }
    }

    private func parseLockDepth(_ header: String?) -> WebDAVLock.LockDepth {
        switch header?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "0": return .zero
        default: return .infinity
        }
    }

    private func parseTimeout(_ header: String?) -> TimeInterval? {
        guard let raw = header else { return nil }
        for part in raw.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed == "infinite" {
                return 86400
            }
            if trimmed.hasPrefix("second-") {
                let secondsStr = trimmed.dropFirst("second-".count)
                if let seconds = TimeInterval(secondsStr), seconds > 0 {
                    return seconds
                }
            }
        }
        return nil
    }

    private func parseLockToken(_ header: String?) -> String? {
        guard let raw = header else { return nil }
        var t = raw.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("<") { t = String(t.dropFirst()) }
        if t.hasSuffix(">") { t = String(t.dropLast()) }
        return t.isEmpty ? nil : t
    }

    private struct IfTerm {
        let token: String
        let negated: Bool
    }

    private struct IfClause {
        let targetPath: String
        let terms: [IfTerm]
    }

    private struct ParsedIfHeader {
        let allTokens: Set<String>
        let clauses: [IfClause]?
    }

    /// Parse RFC 4918 `If` header supporting both tagged (`<href> (<token>)`) and untagged (`(<token>)`) lists and `Not`
    private func parseIfHeaderConditions(_ header: String?, defaultPath: String) -> ParsedIfHeader {
        guard let ifHeader = header, !ifHeader.trimmingCharacters(in: .whitespaces).isEmpty else {
            return ParsedIfHeader(allTokens: [], clauses: nil)
        }

        var allTokens: Set<String> = []
        var clauses: [IfClause] = []

        var currentTarget = defaultPath
        var index = ifHeader.startIndex

        while index < ifHeader.endIndex {
            let ch = ifHeader[index]
            if ch.isWhitespace {
                index = ifHeader.index(after: index)
                continue
            }

            // Tagged resource URI: <http://host/path> or </path>
            if ch == "<" {
                if let close = ifHeader[ifHeader.index(after: index)...].firstIndex(of: ">") {
                    let tag = String(ifHeader[ifHeader.index(after: index)..<close])
                    if let url = URL(string: tag), !url.path.isEmpty {
                        currentTarget = (try? WebDAVPath.canonicalizeURI(url.path)) ?? url.path
                    } else if tag.hasPrefix("/") {
                        currentTarget = (try? WebDAVPath.canonicalizeURI(tag)) ?? tag
                    }
                    index = ifHeader.index(after: close)
                    continue
                }
            }

            // Condition list: ( ... )
            if ch == "(" {
                if let close = ifHeader[ifHeader.index(after: index)...].firstIndex(of: ")") {
                    let listContent = String(ifHeader[ifHeader.index(after: index)..<close])
                    var terms: [IfTerm] = []
                    var pos = listContent.startIndex
                    var nextNegated = false

                    while pos < listContent.endIndex {
                        if listContent[pos].isWhitespace {
                            pos = listContent.index(after: pos)
                            continue
                        }
                        if listContent[pos...].lowercased().hasPrefix("not") {
                            let afterNot = listContent.index(pos, offsetBy: 3)
                            if afterNot == listContent.endIndex || listContent[afterNot].isWhitespace {
                                nextNegated = true
                                pos = afterNot
                                continue
                            }
                        }
                        if listContent[pos] == "<" {
                            if let endTok = listContent[listContent.index(after: pos)...].firstIndex(of: ">") {
                                let token = String(listContent[listContent.index(after: pos)..<endTok])
                                if !nextNegated {
                                    allTokens.insert(token)
                                }
                                terms.append(IfTerm(token: token, negated: nextNegated))
                                nextNegated = false
                                pos = listContent.index(after: endTok)
                                continue
                            }
                        }
                        // Skip ETag `[...]` or unknown tokens
                        if listContent[pos] == "[" {
                            if let endBracket = listContent[listContent.index(after: pos)...].firstIndex(of: "]") {
                                nextNegated = false
                                pos = listContent.index(after: endBracket)
                                continue
                            }
                        }
                        pos = listContent.index(after: pos)
                    }

                    if !terms.isEmpty {
                        clauses.append(IfClause(targetPath: currentTarget, terms: terms))
                    }
                    index = ifHeader.index(after: close)
                    continue
                }
            }

            index = ifHeader.index(after: index)
        }

        return ParsedIfHeader(allTokens: allTokens, clauses: clauses.isEmpty ? nil : clauses)
    }

    private func parseDestinationPath(_ header: String?) -> String? {
        guard let dest = header else { return nil }
        let rawPath: String
        if let url = URL(string: dest), url.scheme != nil {
            // Extract raw path portion preserving percent-encoding so canonicalizeURI splits before decoding
            if let schemeRange = dest.range(of: "://"),
               let slashIndex = dest[schemeRange.upperBound...].firstIndex(of: "/") {
                rawPath = String(dest[slashIndex...])
            } else {
                rawPath = "/"
            }
        } else {
            rawPath = dest
        }
        return try? WebDAVPath.canonicalizeURI(rawPath)
    }

    /// Validate that Destination header is an absolute HTTP(S) URI pointing to the same server
    private func validateDestination(_ header: String?, request: HTTPRequestHead) -> WebDAVResponse? {
        guard let dest = header, let destURL = URL(string: dest) else {
            return .badRequest(message: "Missing or invalid Destination header")
        }

        guard let scheme = destURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .badRequest(message: "Destination must be an absolute URL with http or https scheme")
        }

        guard let destHost = destURL.host?.lowercased(), !destHost.isEmpty else {
            return .badRequest(message: "Destination missing host")
        }

        // Normalize host:port on both sides (handling default ports 80/443)
        let defaultDestPort = (scheme == "https") ? 443 : 80
        let destPort = destURL.port ?? defaultDestPort

        let rawRequestHost = (request.headers.first(name: "Host") ?? serverHost).lowercased()
        let reqParts = rawRequestHost.split(separator: ":", maxSplits: 1)
        let reqHost = String(reqParts[0])
        let reqPort = (reqParts.count == 2 ? Int(reqParts[1]) : nil) ?? defaultDestPort

        if destHost != reqHost || destPort != reqPort {
            return .badGateway()
        }

        // Validate destination path is canonicalizable (no traversal / %00)
        if parseDestinationPath(dest) == nil {
            return .badRequest(message: "Invalid Destination path")
        }

        return nil
    }

    private func formatHTTPDate(_ date: Date) -> String {
        httpDateFormatter.string(from: date)
    }

    private func formatISO8601Date(_ date: Date) -> String {
        iso8601Formatter.string(from: date)
    }

    private func formatETag(_ etag: String) -> String {
        let sanitized = etag
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        return "\"\(sanitized)\""
    }

    private func escapeXML(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private func sanitizeXMLTagName(_ name: String) -> String {
        // XML NCName allows letters, digits, '_', '-', '.' (not starting with digit)
        let filtered = name.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "."
        }
        let result = String(String.UnicodeScalarView(filtered))
        return result.isEmpty ? "prop" : result
    }

    private func decodeApplePropertyValue(_ value: String) -> Data {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = Data(base64Encoded: trimmed) {
            return data
        }
        return Data(trimmed.utf8)
    }

    // MARK: - PROPFIND Response Building

    private func buildPropfindResponse(entries: [WebDAVFileInfo], request: PropfindRequest) async -> String {
        var xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
        """

        for entry in entries {
            let encodedHref = urlEncodePath(entry.href)

            switch request {
            case .propname:
                xml += await buildPropnameResponse(href: encodedHref, entry: entry)
            case .allprop(let include):
                xml += await buildAllpropResponse(href: encodedHref, entry: entry, include: include)
            case .prop(let requestedProps):
                xml += await buildPropResponse(href: encodedHref, entry: entry, requestedProps: requestedProps)
            }
        }

        xml += "\n</D:multistatus>"
        return xml
    }

    private func buildPropnameResponse(href: String, entry: WebDAVFileInfo) async -> String {
        let deadProps = await propertyManager.getPropertyNames(path: entry.href)
        let deadPropNames = deadProps.map { prop in
            let tag = sanitizeXMLTagName(prop.localName)
            return "<\(tag) xmlns=\"\(escapeXML(prop.namespace))\"/>"
        }.joined(separator: "\n                        ")

        return """

            <D:response>
                <D:href>\(escapeXML(href))</D:href>
                <D:propstat>
                    <D:prop>
                        <D:resourcetype/>
                        <D:getcontentlength/>
                        <D:getcontenttype/>
                        <D:getlastmodified/>
                        <D:creationdate/>
                        <D:getetag/>
                        <D:displayname/>
                        <D:lockdiscovery/>
                        <D:supportedlock/>
                        \(deadPropNames)
                    </D:prop>
                    <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
            </D:response>
        """
    }

    private func buildAllpropResponse(href: String, entry: WebDAVFileInfo, include: [WebDAVPropertyName]) async -> String {
        let resourceType = entry.isDirectory ? "<D:collection/>" : ""
        let lastModified = formatHTTPDate(entry.modificationDate)
        let creationDate = formatISO8601Date(entry.creationDate)
        let contentType = entry.isDirectory ? "httpd/unix-directory" : "application/octet-stream"

        let locks = await lockManager.getLocksOnPath(path: entry.href)
        let lockDiscovery = locks.map { $0.buildActiveLockXML(serverHost: serverHost) }.joined()

        let deadProps = await propertyManager.getAllProperties(path: entry.href)
        let deadPropsXML = deadProps.map { name, value in
            let tag = sanitizeXMLTagName(name.localName)
            return "<\(tag) xmlns=\"\(escapeXML(name.namespace))\">\(escapeXML(value))</\(tag)>"
        }.joined(separator: "\n                        ")

        return """

            <D:response>
                <D:href>\(escapeXML(href))</D:href>
                <D:propstat>
                    <D:prop>
                        <D:resourcetype>\(resourceType)</D:resourcetype>
                        <D:getcontentlength>\(entry.size)</D:getcontentlength>
                        <D:getcontenttype>\(contentType)</D:getcontenttype>
                        <D:getlastmodified>\(lastModified)</D:getlastmodified>
                        <D:creationdate>\(creationDate)</D:creationdate>
                        <D:getetag>\(escapeXML(formatETag(entry.etag)))</D:getetag>
                        <D:displayname>\(escapeXML(entry.displayName))</D:displayname>
                        <D:lockdiscovery>\(lockDiscovery)</D:lockdiscovery>
                        <D:supportedlock>
                            <D:lockentry>
                                <D:lockscope><D:exclusive/></D:lockscope>
                                <D:locktype><D:write/></D:locktype>
                            </D:lockentry>
                            <D:lockentry>
                                <D:lockscope><D:shared/></D:lockscope>
                                <D:locktype><D:write/></D:locktype>
                            </D:lockentry>
                        </D:supportedlock>
                        \(deadPropsXML)
                    </D:prop>
                    <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
            </D:response>
        """
    }

    private func buildPropResponse(href: String, entry: WebDAVFileInfo, requestedProps: [WebDAVPropertyName]) async -> String {
        var foundProps: [(openTag: String, closeTag: String, value: String)] = []
        var notFoundProps: [String] = []

        let resourceType = entry.isDirectory ? "<D:collection/>" : ""
        let lastModified = formatHTTPDate(entry.modificationDate)
        let creationDate = formatISO8601Date(entry.creationDate)
        let contentType = entry.isDirectory ? "httpd/unix-directory" : "application/octet-stream"

        for prop in requestedProps {
            let safeTag = sanitizeXMLTagName(prop.localName)
            if prop.namespace == WebDAVPropertyName.davNamespace {
                switch prop.localName {
                case "resourcetype":
                    foundProps.append(("D:resourcetype", "D:resourcetype", resourceType))
                case "getcontentlength":
                    foundProps.append(("D:getcontentlength", "D:getcontentlength", "\(entry.size)"))
                case "getcontenttype":
                    foundProps.append(("D:getcontenttype", "D:getcontenttype", contentType))
                case "getlastmodified":
                    foundProps.append(("D:getlastmodified", "D:getlastmodified", lastModified))
                case "creationdate":
                    foundProps.append(("D:creationdate", "D:creationdate", creationDate))
                case "getetag":
                    foundProps.append(("D:getetag", "D:getetag", escapeXML(formatETag(entry.etag))))
                case "displayname":
                    foundProps.append(("D:displayname", "D:displayname", escapeXML(entry.displayName)))
                case "lockdiscovery":
                    let locks = await lockManager.getLocksOnPath(path: entry.href)
                    let lockXML = locks.map { $0.buildActiveLockXML(serverHost: serverHost) }.joined()
                    foundProps.append(("D:lockdiscovery", "D:lockdiscovery", lockXML))
                case "supportedlock":
                    let supportedLock = """
                    <D:lockentry>
                        <D:lockscope><D:exclusive/></D:lockscope>
                        <D:locktype><D:write/></D:locktype>
                    </D:lockentry>
                    <D:lockentry>
                        <D:lockscope><D:shared/></D:lockscope>
                        <D:locktype><D:write/></D:locktype>
                    </D:lockentry>
                    """
                    foundProps.append(("D:supportedlock", "D:supportedlock", supportedLock))
                default:
                    notFoundProps.append("D:\(safeTag)")
                }
            } else {
                let escapedNS = escapeXML(prop.namespace)
                if let value = await propertyManager.getProperty(path: entry.href, name: prop) {
                    foundProps.append(("\(safeTag) xmlns=\"\(escapedNS)\"", safeTag, escapeXML(value)))
                } else {
                    notFoundProps.append("\(safeTag) xmlns=\"\(escapedNS)\"")
                }
            }
        }

        var response = """

            <D:response>
                <D:href>\(escapeXML(href))</D:href>
        """

        if !foundProps.isEmpty {
            let propsXML = foundProps.map { "<\($0.openTag)>\($0.value)</\($0.closeTag)>" }.joined(separator: "\n                        ")
            response += """

                <D:propstat>
                    <D:prop>
                        \(propsXML)
                    </D:prop>
                    <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
            """
        }

        if !notFoundProps.isEmpty {
            let notFoundXML = notFoundProps.map { "<\($0)/>" }.joined(separator: "\n                        ")
            response += """

                <D:propstat>
                    <D:prop>
                        \(notFoundXML)
                    </D:prop>
                    <D:status>HTTP/1.1 404 Not Found</D:status>
                </D:propstat>
            """
        }

        response += """

            </D:response>
        """

        return response
    }

    // MARK: - PROPPATCH Response Building

    private func buildProppatchResponse(path: String, results: [(WebDAVPropertyName, HTTPResponseStatus, String?)]) -> String {
        var xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
            <D:response>
                <D:href>\(escapeXML(urlEncodePath(path)))</D:href>
        """

        var byStatus: [Int: [(WebDAVPropertyName, String?)]] = [:]
        for (name, status, precond) in results {
            byStatus[Int(status.code), default: []].append((name, precond))
        }

        for (statusCode, props) in byStatus.sorted(by: { $0.key < $1.key }) {
            let status = HTTPResponseStatus(statusCode: statusCode)
            let propsXML = props.map { name, _ in
                let safeTag = sanitizeXMLTagName(name.localName)
                if name.namespace == WebDAVPropertyName.davNamespace {
                    return "<D:\(safeTag)/>"
                } else {
                    return "<\(safeTag) xmlns=\"\(escapeXML(name.namespace))\"/>"
                }
            }.joined(separator: "\n                    ")

            let errorXML: String
            if let precond = props.first?.1 {
                errorXML = "\n                <D:error><D:\(precond)/></D:error>"
            } else {
                errorXML = ""
            }

            xml += """

                <D:propstat>
                    <D:prop>
                        \(propsXML)
                    </D:prop>
                    <D:status>HTTP/1.1 \(status.code) \(status.reasonPhrase)</D:status>\(errorXML)
                </D:propstat>
            """
        }

        xml += """

            </D:response>
        </D:multistatus>
        """

        return xml
    }

    private func urlEncodePath(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { component in
                String(component).addingPercentEncoding(withAllowedCharacters: allowed) ?? String(component)
            }
            .joined(separator: "/")
    }

    private func buildDirectoryListing(path: String, entries: [WebDAVFileInfo]) -> String {
        var html = """
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="utf-8">
            <title>Index of \(escapeXML(path))</title>
            <style>
                body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 2em; }
                table { border-collapse: collapse; width: 100%; }
                th, td { text-align: left; padding: 0.5em; border-bottom: 1px solid #ddd; }
                a { text-decoration: none; color: #0066cc; }
                a:hover { text-decoration: underline; }
                .size { text-align: right; }
                .dir { font-weight: bold; }
            </style>
        </head>
        <body>
            <h1>Index of \(escapeXML(path))</h1>
            <table>
                <tr><th>Name</th><th>Size</th><th>Modified</th></tr>
        """

        if path != "/" && !path.isEmpty {
            let parent = (path as NSString).deletingLastPathComponent
            let encodedParent = urlEncodePath(parent.isEmpty ? "/" : parent)
            html += """
                <tr>
                    <td class="dir"><a href="\(escapeXML(encodedParent))">..</a></td>
                    <td>-</td>
                    <td>-</td>
                </tr>
            """
        }

        for entry in entries.dropFirst() {
            let encodedHref = urlEncodePath(entry.href)
            let sizeStr = entry.isDirectory ? "-" : formatSize(entry.size)
            let dateStr = formatHTTPDate(entry.modificationDate)
            let className = entry.isDirectory ? "dir" : ""

            html += """
                <tr>
                    <td class="\(className)"><a href="\(escapeXML(encodedHref))">\(escapeXML(entry.displayName))\(entry.isDirectory ? "/" : "")</a></td>
                    <td class="size">\(sizeStr)</td>
                    <td>\(dateStr)</td>
                </tr>
            """
        }

        html += """
            </table>
        </body>
        </html>
        """

        return html
    }

    private func formatSize(_ size: UInt64) -> String {
        if size < 1024 {
            return "\(size) B"
        } else if size < 1024 * 1024 {
            return String(format: "%.1f KB", Double(size) / 1024)
        } else if size < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", Double(size) / (1024 * 1024))
        } else {
            return String(format: "%.1f GB", Double(size) / (1024 * 1024 * 1024))
        }
    }
}
