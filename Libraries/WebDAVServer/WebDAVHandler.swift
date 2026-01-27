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

    static func locked(lockTokens: [String]) -> WebDAVResponse {
        let tokensXML = lockTokens.map { "<D:href>\($0)</D:href>" }.joined()
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:error xmlns:D="DAV:">
            <D:lock-token-submitted>
                \(tokensXML)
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
    private let lockManager = WebDAVLockManager()
    private let propertyManager = WebDAVPropertyManager()
    private let serverHost: String

    init(backend: WebDAVBackend, serverHost: String = "localhost") {
        self.backend = backend
        self.serverHost = serverHost
    }

    func handle(request: HTTPRequestHead, body: ByteBuffer) async -> WebDAVResponse {
        let path = decodePath(request.uri)
        logger.info("\(request.method.rawValue) \(path)")

        // Early filter for macOS metadata files that will never exist on Classic Mac.
        // Finder probes for these on every volume, but System 7/8/9 predates all of them.
        // Returning 404 immediately avoids hitting the slow AppleTalk/AFP stack.
        if isMacOSMetadataPath(path) {
            logger.info("Filtered macOS metadata: \(path)")
            return .notFound()
        }

        // Extract and validate HTTP Basic Auth credentials
        guard let credentials = extractBasicAuth(from: request) else {
            return .unauthorized(realm: "AfterTalk AFP")
        }

        do {
            // Authenticate/connect to backend with credentials
            try await backend.ensureConnected(username: credentials.username, password: credentials.password)

            switch request.method.rawValue {
            case "OPTIONS":
                return handleOptions(path: path)

            case "GET":
                return try await handleGet(path: path, request: request)

            case "HEAD":
                return try await handleHead(path: path)

            case "PUT":
                // Check lock access for write operations
                let lockCheck = try await checkLockForWrite(path: path, request: request)
                if let response = lockCheck { return response }
                return try await handlePut(path: path, body: body)

            case "DELETE":
                let lockCheck = try await checkLockForWrite(path: path, request: request)
                if let response = lockCheck { return response }
                let response = try await handleDelete(path: path)
                // Clean up properties for deleted resource
                await propertyManager.removeAllProperties(path: path)
                return response

            case "MKCOL":
                let lockCheck = try await checkLockForWrite(path: path, request: request)
                if let response = lockCheck { return response }
                return try await handleMkcol(path: path, body: body)

            case "COPY":
                let destination = request.headers.first(name: "Destination")
                let overwrite = request.headers.first(name: "Overwrite") != "F"
                let depth = parseDepth(request.headers.first(name: "Depth"))
                // Validate destination host
                if let destValidation = validateDestination(destination, request: request) {
                    return destValidation
                }
                // Check lock on destination
                if let destPath = parseDestinationPath(destination) {
                    let lockCheck = try await checkLockForWrite(path: destPath, request: request)
                    if let response = lockCheck { return response }
                }
                return try await handleCopy(path: path, destination: destination, overwrite: overwrite, depth: depth)

            case "MOVE":
                let destination = request.headers.first(name: "Destination")
                let overwrite = request.headers.first(name: "Overwrite") != "F"
                // Validate destination host
                if let destValidation = validateDestination(destination, request: request) {
                    return destValidation
                }
                // Check locks on both source and destination
                let lockCheck = try await checkLockForWrite(path: path, request: request)
                if let response = lockCheck { return response }
                if let destPath = parseDestinationPath(destination) {
                    let destLockCheck = try await checkLockForWrite(path: destPath, request: request)
                    if let response = destLockCheck { return response }
                }
                let response = try await handleMove(path: path, destination: destination, overwrite: overwrite)
                // Move properties
                if let destPath = parseDestinationPath(destination) {
                    await propertyManager.moveProperties(from: path, to: destPath)
                }
                return response

            case "PROPFIND":
                let depth = parseDepth(request.headers.first(name: "Depth"))
                return try await handlePropfind(path: path, depth: depth, body: body)

            case "PROPPATCH":
                let lockCheck = try await checkLockForWrite(path: path, request: request)
                if let response = lockCheck { return response }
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
        } catch WebDAVError.conflict {
            return .conflict()
        } catch WebDAVError.preconditionFailed {
            return .preconditionFailed()
        } catch WebDAVError.unauthorized {
            return .unauthorized(realm: "AfterTalk AFP")
        } catch let error as AFPError {
            // Convert AFP errors to HTTP status codes
            if case .afpError(let code, _) = error {
                switch code {
                case -5018, -5019:  // Object not found / access denied
                    logger.warning("AFP not found: \(path) (code: \(code))")
                    return .notFound()
                case -5000:  // Access denied
                    return .forbidden()
                default:
                    logger.error("AFP error: \(code)")
                    return .internalServerError()
                }
            }
            logger.error("WebDAV error: \(error)")
            return .internalServerError()
        } catch {
            logger.error("WebDAV error: \(error)")
            return .internalServerError()
        }
    }

    // MARK: - Lock Checking

    /// Check if a write operation is allowed given the current lock state
    /// Returns nil if access is allowed, or an error response if locked
    private func checkLockForWrite(path: String, request: HTTPRequestHead) async throws -> WebDAVResponse? {
        let submittedTokens = parseIfHeader(request.headers.first(name: "If"))
        let result = await lockManager.checkLockAccess(path: path, submittedTokens: submittedTokens)

        switch result {
        case .unlocked, .accessGranted:
            return nil
        case .locked(let locks):
            return .locked(lockTokens: locks.map { $0.token })
        }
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

    private func handleGet(path: String, request: HTTPRequestHead) async throws -> WebDAVResponse {
        let rangeHeader = request.headers.first(name: "Range")

        let info = try await backend.getInfo(path: path)

        // For collections, could return directory listing or redirect
        if info.isDirectory {
            // Return Content-Location for collection without trailing slash
            var headers: [(String, String)] = []
            if !path.hasSuffix("/") {
                headers.append(("Content-Location", path + "/"))
            }
            // Return simple directory listing
            let entries = try await backend.listProperties(path: path, depth: 1)
            let html = buildDirectoryListing(path: path, entries: entries)
            var buffer = ByteBuffer()
            buffer.writeString(html)
            headers.append(("Content-Type", "text/html; charset=utf-8"))
            return WebDAVResponse(status: .ok, headers: headers, body: buffer)
        }

        let contentType = "application/octet-stream"
        let totalSize = Int(info.size)

        // Handle Range request (RFC 7233)
        if let rangeHeader = rangeHeader, let range = parseRangeHeader(rangeHeader, totalSize: totalSize) {
            let (start, end) = range
            logger.info("GET \(path) Range: \(rangeHeader) -> reading bytes \(start)-\(end)/\(totalSize)")

            // Use efficient range read - only fetches the requested bytes from AFP
            let rangeData = try await backend.readFileRange(path: path, start: start, end: end)

            var buffer = ByteBuffer()
            buffer.writeBytes(rangeData)

            let headers: [(String, String)] = [
                ("Content-Type", contentType),
                ("Content-Range", "bytes \(start)-\(end)/\(totalSize)"),
                ("Accept-Ranges", "bytes")
            ]

            return WebDAVResponse(
                status: .init(statusCode: 206, reasonPhrase: "Partial Content"),
                headers: headers,
                body: buffer
            )
        }

        // Full file response
        // Log all headers for large files to understand why Finder is requesting them
        if totalSize > 100_000 {
            var headerStr = ""
            for (name, value) in request.headers {
                headerStr += "\(name): \(value), "
            }
            logger.warning("GET \(path) - LARGE FILE (\(totalSize) bytes) Headers: \(headerStr)")
        } else {
            logger.info("GET \(path) - reading full file (\(totalSize) bytes)")
        }
        let data = try await backend.readFile(path: path)
        var buffer = ByteBuffer()
        buffer.writeBytes(data)

        var headers: [(String, String)] = [
            ("Content-Type", contentType),
            ("Accept-Ranges", "bytes")
        ]

        return WebDAVResponse(status: .ok, headers: headers, body: buffer)
    }

    /// Parse HTTP Range header (e.g., "bytes=147456-" or "bytes=0-1023")
    /// Returns (start, end) byte positions, or nil if invalid
    private func parseRangeHeader(_ header: String, totalSize: Int) -> (Int, Int)? {
        // Format: "bytes=start-end" or "bytes=start-" or "bytes=-suffix"
        guard header.hasPrefix("bytes=") else { return nil }
        let rangeSpec = String(header.dropFirst("bytes=".count))

        if rangeSpec.hasPrefix("-") {
            // Suffix range: "-500" means last 500 bytes
            guard let suffix = Int(rangeSpec.dropFirst()) else { return nil }
            let start = max(0, totalSize - suffix)
            return (start, totalSize - 1)
        } else if rangeSpec.hasSuffix("-") {
            // Open-ended range: "147456-" means from 147456 to end
            guard let start = Int(rangeSpec.dropLast()) else { return nil }
            guard start < totalSize else { return nil }
            return (start, totalSize - 1)
        } else if rangeSpec.contains("-") {
            // Explicit range: "0-1023"
            let parts = rangeSpec.split(separator: "-")
            guard parts.count == 2,
                  let start = Int(parts[0]),
                  let end = Int(parts[1]) else { return nil }
            guard start <= end, start < totalSize else { return nil }
            return (start, min(end, totalSize - 1))
        }

        return nil
    }

    private func handleHead(path: String) async throws -> WebDAVResponse {
        let info = try await backend.getInfo(path: path)
        var headers = [
            ("Content-Length", "\(info.size)"),
            ("Content-Type", info.isDirectory ? "httpd/unix-directory" : "application/octet-stream"),
            ("Last-Modified", formatHTTPDate(info.modificationDate)),
            ("ETag", "\"\(info.etag)\"")
        ]

        // Add Content-Location for collections without trailing slash
        if info.isDirectory && !path.hasSuffix("/") {
            headers.append(("Content-Location", path + "/"))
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
        // RFC 4918: MKCOL with body must return 415 if not supported
        if body.readableBytes > 0 {
            return .unsupportedMediaType()
        }
        try await backend.createDirectory(path: path)
        return .created()
    }

    private func handleCopy(path: String, destination: String?, overwrite: Bool, depth: Int) async throws -> WebDAVResponse {
        guard let destPath = parseDestinationPath(destination) else {
            return .badRequest(message: "Missing or invalid Destination header")
        }

        // Check if source is a collection and depth is 0 (shallow copy)
        let sourceInfo = try await backend.getInfo(path: path)
        if sourceInfo.isDirectory && depth == 0 {
            // Shallow copy - just create the collection, don't copy contents
            let created = try await backend.createDirectoryIfNotExists(path: destPath, overwrite: overwrite)
            // Copy properties
            await propertyManager.copyProperties(from: path, to: destPath)
            return created ? .created() : .noContent()
        }

        let created = try await backend.copy(from: path, to: destPath, overwrite: overwrite)
        // Copy dead properties
        await propertyManager.copyProperties(from: path, to: destPath)
        return created ? .created() : .noContent()
    }

    private func handleMove(path: String, destination: String?, overwrite: Bool) async throws -> WebDAVResponse {
        guard let destPath = parseDestinationPath(destination) else {
            return .badRequest(message: "Missing or invalid Destination header")
        }
        let created = try await backend.move(from: path, to: destPath, overwrite: overwrite)
        return created ? .created() : .noContent()
    }

    private func handlePropfind(path: String, depth: Int, body: ByteBuffer) async throws -> WebDAVResponse {
        // Parse PROPFIND request body
        let propfindRequest = PropfindRequestParser.parse(Data(body.readableBytesView)) ?? .allprop(include: [])

        let entries = try await backend.listProperties(path: path, depth: depth)
        let xml = await buildPropfindResponse(entries: entries, request: propfindRequest)
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return .multiStatus(body: buffer)
    }

    private func handleProppatch(path: String, body: ByteBuffer) async throws -> WebDAVResponse {
        // Parse PROPPATCH request
        guard let instructions = ProppatchRequestParser.parse(Data(body.readableBytesView)) else {
            return .badRequest(message: "Invalid PROPPATCH request body")
        }

        // Verify the resource exists
        _ = try await backend.getInfo(path: path)

        // Process instructions - collect results
        var propResults: [(WebDAVPropertyName, HTTPResponseStatus, String?)] = []
        var hasError = false

        for instruction in instructions {
            switch instruction {
            case .set(let name, let value):
                if name.isProtected {
                    propResults.append((name, .forbidden, "cannot-modify-protected-property"))
                    hasError = true
                } else if name.isAppleExtendedAttribute {
                    // Handle Apple extended attributes via backend
                    do {
                        // Decode base64 value if present, otherwise use raw bytes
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
                if name.isProtected {
                    propResults.append((name, .forbidden, "cannot-modify-protected-property"))
                    hasError = true
                } else {
                    do {
                        try await propertyManager.removeProperty(path: path, name: name)
                        propResults.append((name, .ok, nil))
                    } catch {
                        propResults.append((name, .conflict, nil))
                        hasError = true
                    }
                }
            }
        }

        // If any error, rollback all changes (atomic) - mark successful ones as failed dependency
        if hasError {
            // In a real implementation, we'd rollback. For now, we just report the error.
            // Mark all successful ones as failed dependency
            propResults = propResults.map { result in
                if result.1 == .ok {
                    return (result.0, .init(statusCode: 424, reasonPhrase: "Failed Dependency"), nil)
                }
                return result
            }
        }

        // Build response
        let xml = buildProppatchResponse(path: path, results: propResults)
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return .multiStatus(body: buffer)
    }

    private func handleLock(path: String, body: ByteBuffer, depth: WebDAVLock.LockDepth, timeout: TimeInterval?, request: HTTPRequestHead) async -> WebDAVResponse {
        let bodyData = Data(body.readableBytesView)

        // Check if this is a lock refresh (no body, If header with token)
        if bodyData.isEmpty {
            let tokens = parseIfHeader(request.headers.first(name: "If"))
            guard let token = tokens.first else {
                return .badRequest(message: "LOCK refresh requires If header with lock token")
            }

            do {
                let refreshedLock = try await lockManager.refreshLock(token: token, timeout: timeout)
                return buildLockResponse(lock: refreshedLock, created: false)
            } catch WebDAVLockManager.LockError.notFound {
                return .preconditionFailed()
            } catch {
                return .internalServerError()
            }
        }

        // Parse lock request
        guard let lockInfo = LockRequestParser.parse(bodyData) else {
            return .badRequest(message: "Invalid LOCK request body")
        }

        // Check if resource exists (determines 200 vs 201 response)
        var resourceExists = true
        do {
            _ = try await backend.getInfo(path: path)
        } catch {
            resourceExists = false
        }

        // Create the lock
        do {
            let lock = try await lockManager.createLock(
                path: path,
                owner: lockInfo.owner,
                depth: depth,
                scope: lockInfo.scope,
                timeout: timeout
            )

            return buildLockResponse(lock: lock, created: !resourceExists)
        } catch WebDAVLockManager.LockError.conflict(let existingToken) {
            return .locked(lockTokens: [existingToken])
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
            try await lockManager.unlock(token: token)
            return .noContent()
        } catch WebDAVLockManager.LockError.notFound {
            // RFC 4918: UNLOCK on non-existent lock returns 409 Conflict
            return .conflict()
        } catch {
            return .internalServerError()
        }
    }

    // MARK: - Helpers

    /// Check if a path is a macOS-specific metadata file that won't exist on Classic Mac.
    ///
    /// Finder probes for these files on every mounted volume to check for macOS features:
    /// - `.DS_Store`: Folder view settings (icon positions, view type, window size)
    /// - `._*` at root: AppleDouble files for volumes (invalid - volumes don't have resource forks)
    /// - `.Spotlight-V100`: Spotlight search index database
    /// - `.metadata_*`: Sentinel files that control Spotlight indexing behavior
    /// - `.ql_*`: Quick Look thumbnail/cache control files
    /// - `.Trashes`, `.fseventsd`, `.TemporaryItems`: Volume-level system folders
    /// - `.hidden`, `.VolumeIcon.icns`: Volume appearance controls
    ///
    /// Classic Mac (System 7/8/9) predates all of these, so they will never exist.
    /// Filtering them here avoids slow AppleTalk/AFP round-trips for guaranteed 404s.
    private func isMacOSMetadataPath(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let filename = components.last else { return false }

        // macOS system files that never exist on Classic Mac
        let macOSSystemFiles: Set<String> = [
            // Finder metadata
            ".DS_Store",
            ".hidden",
            ".VolumeIcon.icns",
            ".com.apple.timemachine.donotpresent",

            // Spotlight indexing
            ".Spotlight-V100",
            ".metadata_never_index",
            ".metadata_never_index_unless_rootfs",
            ".metadata_direct_scope_only",

            // Quick Look
            ".ql_disablethumbnails",
            ".ql_disablecache",

            // Volume-level system folders
            ".Trashes",
            ".fseventsd",
            ".TemporaryItems",
        ]

        if macOSSystemFiles.contains(filename) {
            return true
        }

        // AppleDouble files at root level (e.g., /._Mac7) are invalid.
        // AppleDouble is for files within volumes, not for volumes themselves.
        // Finder checks these when listing the root, but they can never exist.
        if components.count == 1 && filename.hasPrefix("._") {
            return true
        }

        // App bundle subdirectory checks - Finder probes for macOS app bundles.
        // Classic Mac apps don't use the Contents/MacOS/Info.plist structure.
        // Finder checks for both "Contents" and "MacOS" subdirectories.
        if (filename == "Contents" || filename == "MacOS") && components.count >= 2 {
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

        guard authHeader.hasPrefix("Basic ") else {
            return nil
        }

        let base64 = String(authHeader.dropFirst("Basic ".count))
        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }

        guard let colonIndex = decoded.firstIndex(of: ":") else {
            return nil
        }

        let username = String(decoded[..<colonIndex])
        let password = String(decoded[decoded.index(after: colonIndex)...])

        return BasicAuthCredentials(username: username, password: password)
    }

    private func decodePath(_ uri: String) -> String {
        let path = uri.components(separatedBy: "?").first ?? uri
        return path.removingPercentEncoding ?? path
    }

    private func parseDepth(_ header: String?) -> Int {
        switch header {
        case "0": return 0
        case "1": return 1
        default: return Int.max  // "infinity" or missing
        }
    }

    private func parseLockDepth(_ header: String?) -> WebDAVLock.LockDepth {
        switch header {
        case "0": return .zero
        default: return .infinity  // "infinity" or missing
        }
    }

    private func parseTimeout(_ header: String?) -> TimeInterval? {
        guard let timeout = header else { return nil }

        // Format: "Second-NNN" or "Infinite"
        if timeout.lowercased() == "infinite" {
            return 86400  // Cap at 24 hours
        }

        if timeout.lowercased().hasPrefix("second-") {
            let secondsStr = timeout.dropFirst("Second-".count)
            if let seconds = TimeInterval(secondsStr) {
                return seconds
            }
        }

        return nil
    }

    private func parseLockToken(_ header: String?) -> String? {
        guard let token = header else { return nil }
        // Token format: <opaquelocktoken:...>
        var t = token
        if t.hasPrefix("<") { t = String(t.dropFirst()) }
        if t.hasSuffix(">") { t = String(t.dropLast()) }
        return t
    }

    private func parseIfHeader(_ header: String?) -> Set<String> {
        guard let ifHeader = header else { return [] }

        var tokens: Set<String> = []

        // Simple parsing - look for <opaquelocktoken:...> patterns
        let pattern = "<(opaquelocktoken:[^>]+)>"
        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            let matches = regex.matches(in: ifHeader, range: NSRange(ifHeader.startIndex..., in: ifHeader))
            for match in matches {
                if let range = Range(match.range(at: 1), in: ifHeader) {
                    tokens.insert(String(ifHeader[range]))
                }
            }
        }

        return tokens
    }

    private func parseDestinationPath(_ header: String?) -> String? {
        guard let dest = header else { return nil }
        if let url = URL(string: dest) {
            return url.path
        }
        return dest
    }

    /// Validate that Destination header points to the same server
    private func validateDestination(_ header: String?, request: HTTPRequestHead) -> WebDAVResponse? {
        guard let dest = header, let destURL = URL(string: dest) else {
            return .badRequest(message: "Missing or invalid Destination header")
        }

        // RFC 4918: Destination header MUST be an absolute URI
        // Check that it has a valid scheme (http or https)
        guard let scheme = destURL.scheme, !scheme.isEmpty,
              scheme.lowercased() == "http" || scheme.lowercased() == "https" else {
            return .badRequest(message: "Destination must be an absolute URL with http or https scheme")
        }

        // Get the host from the request
        let requestHost = request.headers.first(name: "Host") ?? serverHost

        // Extract host:port from destination URL
        var destHostPort = destURL.host ?? ""
        if let port = destURL.port, port != 80, port != 443 {
            destHostPort += ":\(port)"
        }

        // Compare (case-insensitive)
        if !destHostPort.isEmpty && destHostPort.lowercased() != requestHost.lowercased() {
            // Cross-server operation - not supported
            return .badGateway()
        }

        return nil
    }

    private func formatHTTPDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    private func escapeXML(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Decode Apple property value from PROPPATCH request.
    /// Values are typically base64-encoded binary data.
    private func decodeApplePropertyValue(_ value: String) -> Data {
        // Try base64 decoding first (most common)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = Data(base64Encoded: trimmed) {
            return data
        }
        // Fall back to UTF-8 bytes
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
                // Return only property names
                xml += await buildPropnameResponse(href: encodedHref, entry: entry)

            case .allprop(let include):
                // Return all properties (and any specifically included)
                xml += await buildAllpropResponse(href: encodedHref, entry: entry, include: include)

            case .prop(let requestedProps):
                // Return only requested properties
                xml += await buildPropResponse(href: encodedHref, entry: entry, requestedProps: requestedProps)
            }
        }

        xml += "\n</D:multistatus>"
        return xml
    }

    private func buildPropnameResponse(href: String, entry: WebDAVFileInfo) async -> String {
        let deadProps = await propertyManager.getPropertyNames(path: entry.href)
        let deadPropNames = deadProps.map { "<\($0.localName) xmlns=\"\($0.namespace)\"/>" }.joined(separator: "\n                        ")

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

        // Get locks for this resource
        let locks = await lockManager.getLocksOnPath(path: entry.href)
        let lockDiscovery = locks.map { $0.buildActiveLockXML(serverHost: serverHost) }.joined()

        // Get dead properties
        let deadProps = await propertyManager.getAllProperties(path: entry.href)
        let deadPropsXML = deadProps.map { name, value in
            "<\(name.localName) xmlns=\"\(name.namespace)\">\(value)</\(name.localName)>"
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
                        <D:getetag>"\(entry.etag)"</D:getetag>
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
        var foundProps: [(String, String)] = []
        var notFoundProps: [String] = []

        let resourceType = entry.isDirectory ? "<D:collection/>" : ""
        let lastModified = formatHTTPDate(entry.modificationDate)
        let creationDate = formatISO8601Date(entry.creationDate)
        let contentType = entry.isDirectory ? "httpd/unix-directory" : "application/octet-stream"

        for prop in requestedProps {
            if prop.namespace == WebDAVPropertyName.davNamespace {
                switch prop.localName {
                case "resourcetype":
                    foundProps.append(("D:resourcetype", resourceType))
                case "getcontentlength":
                    foundProps.append(("D:getcontentlength", "\(entry.size)"))
                case "getcontenttype":
                    foundProps.append(("D:getcontenttype", contentType))
                case "getlastmodified":
                    foundProps.append(("D:getlastmodified", lastModified))
                case "creationdate":
                    foundProps.append(("D:creationdate", creationDate))
                case "getetag":
                    foundProps.append(("D:getetag", "\"\(entry.etag)\""))
                case "displayname":
                    foundProps.append(("D:displayname", escapeXML(entry.displayName)))
                case "lockdiscovery":
                    let locks = await lockManager.getLocksOnPath(path: entry.href)
                    let lockXML = locks.map { $0.buildActiveLockXML(serverHost: serverHost) }.joined()
                    foundProps.append(("D:lockdiscovery", lockXML))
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
                    foundProps.append(("D:supportedlock", supportedLock))
                default:
                    notFoundProps.append("D:\(prop.localName)")
                }
            } else {
                // Check dead properties
                if let value = await propertyManager.getProperty(path: entry.href, name: prop) {
                    foundProps.append(("\(prop.localName) xmlns=\"\(prop.namespace)\"", value))
                } else {
                    notFoundProps.append("\(prop.localName) xmlns=\"\(prop.namespace)\"")
                }
            }
        }

        var response = """

            <D:response>
                <D:href>\(escapeXML(href))</D:href>
        """

        // Found properties
        if !foundProps.isEmpty {
            let propsXML = foundProps.map { "<\($0.0)>\($0.1)</\($0.0.components(separatedBy: " ").first!)>" }.joined(separator: "\n                        ")
            response += """

                <D:propstat>
                    <D:prop>
                        \(propsXML)
                    </D:prop>
                    <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
            """
        }

        // Not found properties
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
                <D:href>\(escapeXML(path))</D:href>
        """

        // Group by status
        var byStatus: [Int: [(WebDAVPropertyName, String?)]] = [:]
        for (name, status, precond) in results {
            byStatus[Int(status.code), default: []].append((name, precond))
        }

        for (statusCode, props) in byStatus.sorted(by: { $0.key < $1.key }) {
            let status = HTTPResponseStatus(statusCode: statusCode)
            let propsXML = props.map { name, precond in
                let propElement: String
                if name.namespace == WebDAVPropertyName.davNamespace {
                    propElement = "<D:\(name.localName)/>"
                } else {
                    propElement = "<\(name.localName) xmlns=\"\(name.namespace)\"/>"
                }
                return propElement
            }.joined(separator: "\n                    ")

            // Check if there's a precondition error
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

    private func formatISO8601Date(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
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

        // Add parent directory link if not at root
        if path != "/" && !path.isEmpty {
            let parent = (path as NSString).deletingLastPathComponent
            html += """
                <tr>
                    <td class="dir"><a href="\(escapeXML(parent.isEmpty ? "/" : parent))">..</a></td>
                    <td>-</td>
                    <td>-</td>
                </tr>
            """
        }

        // Skip the first entry (it's the directory itself)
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
