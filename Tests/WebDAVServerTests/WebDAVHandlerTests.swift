// WebDAVHandlerTests.swift
// Tests
//
// Unit tests for WebDAVHandler

import Testing
import Foundation
import NIOCore
import NIOHTTP1
@testable import WebDAVServer
@testable import AFPProtocol

// MARK: - Mock Backend

/// Mock WebDAV backend for testing
class TrackingWebDAVBackend: WebDAVBackend, @unchecked Sendable {
    // Track calls for verification
    var ensureConnectedCalls: [(username: String, password: String)] = []
    var getInfoCalls: [String] = []
    var readFileCalls: [String] = []
    var readFileRangeCalls: [(path: String, start: Int, end: Int)] = []
    var writeFileCalls: [(path: String, data: Data)] = []
    var deleteCalls: [String] = []
    var createDirectoryCalls: [String] = []
    var createDirectoryIfNotExistsCalls: [(path: String, overwrite: Bool)] = []
    var copyCalls: [(from: String, to: String, overwrite: Bool)] = []
    var moveCalls: [(from: String, to: String, overwrite: Bool)] = []
    var listPropertiesCalls: [(path: String, depth: Int)] = []
    var getAppleExtendedAttributeCalls: [(path: String, name: String)] = []
    var setAppleExtendedAttributeCalls: [(path: String, name: String, value: Data)] = []

    // Configurable responses
    var ensureConnectedError: Error?
    var validCredentials: (username: String, password: String)?
    var fileInfos: [String: WebDAVFileInfo] = [:]
    var fileContents: [String: Data] = [:]
    var writeFileReturnsCreated: Bool = true
    var deleteError: Error?
    var createDirectoryError: Error?
    var createDirectoryIfNotExistsReturnsCreated: Bool = true
    var copyReturnsCreated: Bool = true
    var copyError: Error?
    var moveReturnsCreated: Bool = true
    var moveError: Error?
    var listPropertiesResults: [String: [WebDAVFileInfo]] = [:]
    var appleExtendedAttributes: [String: [String: Data]] = [:]

    func ensureConnected(username: String, password: String) async throws {
        ensureConnectedCalls.append((username, password))
        if let error = ensureConnectedError {
            throw error
        }
        if let valid = validCredentials {
            if username != valid.username || password != valid.password {
                throw WebDAVError.unauthorized
            }
        }
    }

    func getInfo(path: String) async throws -> WebDAVFileInfo {
        getInfoCalls.append(path)
        guard let info = fileInfos[path] else {
            throw WebDAVError.notFound
        }
        return info
    }

    func readFile(path: String) async throws -> Data {
        readFileCalls.append(path)
        guard let data = fileContents[path] else {
            throw WebDAVError.notFound
        }
        return data
    }

    func readFileRange(path: String, start: Int, end: Int) async throws -> Data {
        readFileRangeCalls.append((path, start, end))
        guard let data = fileContents[path] else {
            throw WebDAVError.notFound
        }
        guard start < data.count else { return Data() }
        let actualEnd = min(end, data.count - 1)
        return data[start...actualEnd]
    }

    func writeFile(path: String, data: Data) async throws -> Bool {
        writeFileCalls.append((path, data))
        return writeFileReturnsCreated
    }

    func delete(path: String) async throws {
        deleteCalls.append(path)
        if let error = deleteError {
            throw error
        }
    }

    func createDirectory(path: String) async throws {
        createDirectoryCalls.append(path)
        if let error = createDirectoryError {
            throw error
        }
    }

    func createDirectoryIfNotExists(path: String, overwrite: Bool) async throws -> Bool {
        createDirectoryIfNotExistsCalls.append((path, overwrite))
        return createDirectoryIfNotExistsReturnsCreated
    }

    func copy(from: String, to: String, overwrite: Bool) async throws -> Bool {
        copyCalls.append((from, to, overwrite))
        if let error = copyError {
            throw error
        }
        return copyReturnsCreated
    }

    func move(from: String, to: String, overwrite: Bool) async throws -> Bool {
        moveCalls.append((from, to, overwrite))
        if let error = moveError {
            throw error
        }
        return moveReturnsCreated
    }

    func listProperties(path: String, depth: Int) async throws -> [WebDAVFileInfo] {
        listPropertiesCalls.append((path, depth))
        guard let results = listPropertiesResults[path] else {
            throw WebDAVError.notFound
        }
        return results
    }

    func getAppleExtendedAttribute(path: String, name: String) async throws -> Data? {
        getAppleExtendedAttributeCalls.append((path, name))
        return appleExtendedAttributes[path]?[name]
    }

    func setAppleExtendedAttribute(path: String, name: String, value: Data) async throws {
        setAppleExtendedAttributeCalls.append((path, name, value))
        if appleExtendedAttributes[path] == nil {
            appleExtendedAttributes[path] = [:]
        }
        appleExtendedAttributes[path]?[name] = value
    }
}

// MARK: - Test Helpers

/// Helper to create HTTP request head
func makeRequest(
    method: String,
    uri: String,
    headers: [(String, String)] = []
) -> HTTPRequestHead {
    var httpHeaders = HTTPHeaders()
    for (name, value) in headers {
        httpHeaders.add(name: name, value: value)
    }
    return HTTPRequestHead(
        version: .http1_1,
        method: HTTPMethod(rawValue: method),
        uri: uri,
        headers: httpHeaders
    )
}

/// Helper to create basic auth header value
func basicAuth(username: String, password: String) -> String {
    let credentials = "\(username):\(password)"
    let data = credentials.data(using: .utf8)!
    return "Basic \(data.base64EncodedString())"
}

/// Helper to create a sample file info
func makeFileInfo(
    href: String,
    displayName: String? = nil,
    isDirectory: Bool = false,
    size: UInt64 = 0,
    modificationDate: Date = Date(),
    creationDate: Date = Date()
) -> WebDAVFileInfo {
    WebDAVFileInfo(
        href: href,
        displayName: displayName ?? (href as NSString).lastPathComponent,
        isDirectory: isDirectory,
        size: size,
        modificationDate: modificationDate,
        creationDate: creationDate
    )
}

// MARK: - WebDAVResponse Tests

@Suite struct WebDAVResponseTests {

    @Test func okResponse() {
        let response = WebDAVResponse.ok()
        #expect(response.status == .ok)
        #expect(response.body == nil)
    }

    @Test func okResponseWithBody() {
        var buffer = ByteBuffer()
        buffer.writeString("test content")
        let response = WebDAVResponse.ok(body: buffer, contentType: "text/plain")

        #expect(response.status == .ok)
        #expect(response.body != nil)
        #expect(response.headers.contains { $0.0 == "Content-Type" && $0.1 == "text/plain" })
    }

    @Test func createdResponse() {
        let response = WebDAVResponse.created()
        #expect(response.status == .created)
    }

    @Test func noContentResponse() {
        let response = WebDAVResponse.noContent()
        #expect(response.status == .noContent)
    }

    @Test func multiStatusResponse() {
        var buffer = ByteBuffer()
        buffer.writeString("<xml/>")
        let response = WebDAVResponse.multiStatus(body: buffer)

        #expect(response.status.code == 207)
        #expect(response.headers.contains { $0.0 == "Content-Type" && $0.1 == "application/xml; charset=utf-8" })
    }

    @Test func notFoundResponse() {
        let response = WebDAVResponse.notFound()
        #expect(response.status == .notFound)
    }

    @Test func methodNotAllowedResponse() {
        let response = WebDAVResponse.methodNotAllowed()
        #expect(response.status == .methodNotAllowed)
    }

    @Test func conflictResponse() {
        let response = WebDAVResponse.conflict()
        #expect(response.status == .conflict)
    }

    @Test func preconditionFailedResponse() {
        let response = WebDAVResponse.preconditionFailed()
        #expect(response.status == .preconditionFailed)
    }

    @Test func lockedResponse() {
        let response = WebDAVResponse.locked(lockedHrefs: ["/locked/file1.txt", "/locked/file2.txt"])
        #expect(response.status.code == 423)
        #expect(response.body != nil)
        let bodyString = String(buffer: response.body!)
        #expect(bodyString.contains("lock-token-submitted"))
        #expect(bodyString.contains("/locked/file1.txt"))
        #expect(bodyString.contains("/locked/file2.txt"))
    }

    @Test func failedDependencyResponse() {
        let response = WebDAVResponse.failedDependency()
        #expect(response.status.code == 424)
    }

    @Test func internalServerErrorResponse() {
        let response = WebDAVResponse.internalServerError()
        #expect(response.status == .internalServerError)
    }

    @Test func unauthorizedResponse() {
        let response = WebDAVResponse.unauthorized(realm: "TestRealm")
        #expect(response.status == .unauthorized)
        #expect(response.headers.contains { $0.0 == "WWW-Authenticate" && $0.1.contains("TestRealm") })
    }

    @Test func badRequestResponse() {
        let response = WebDAVResponse.badRequest()
        #expect(response.status == .badRequest)
        #expect(response.body == nil)
    }

    @Test func badRequestResponseWithMessage() {
        let response = WebDAVResponse.badRequest(message: "Invalid input")
        #expect(response.status == .badRequest)
        #expect(response.body != nil)
        let bodyString = String(buffer: response.body!)
        #expect(bodyString == "Invalid input")
    }

    @Test func unsupportedMediaTypeResponse() {
        let response = WebDAVResponse.unsupportedMediaType()
        #expect(response.status == .unsupportedMediaType)
    }

    @Test func badGatewayResponse() {
        let response = WebDAVResponse.badGateway()
        #expect(response.status == .badGateway)
    }

    @Test func forbiddenResponse() {
        let response = WebDAVResponse.forbidden()
        #expect(response.status == .forbidden)
        #expect(response.body == nil)
    }

    @Test func forbiddenResponseWithPrecondition() {
        let response = WebDAVResponse.forbidden(precondition: "cannot-modify-protected-property")
        #expect(response.status == .forbidden)
        #expect(response.body != nil)
        let bodyString = String(buffer: response.body!)
        #expect(bodyString.contains("cannot-modify-protected-property"))
    }
}

// MARK: - Authentication Tests

@Suite struct WebDAVHandlerAuthTests {

    @Test func missingAuthorizationHeader() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(method: "GET", uri: "/test.txt")
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .unauthorized)
        #expect(response.headers.contains { $0.0 == "WWW-Authenticate" })
    }

    @Test func invalidAuthorizationFormat() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", "Bearer token")]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .unauthorized)
    }

    @Test func invalidBase64Credentials() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", "Basic not-valid-base64!!!")]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .unauthorized)
    }

    @Test func credentialsWithoutColon() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Base64 of "usernamenopassword"
        let encoded = Data("usernamenopassword".utf8).base64EncodedString()
        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", "Basic \(encoded)")]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .unauthorized)
    }

    @Test func validCredentials() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)
        backend.fileContents["/test.txt"] = Data("test content".utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "user", password: "pass"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        #expect(backend.ensureConnectedCalls.count == 1)
        #expect(backend.ensureConnectedCalls[0].username == "user")
        #expect(backend.ensureConnectedCalls[0].password == "pass")
    }

    @Test func backendRejectsCredentials() async {
        let backend = TrackingWebDAVBackend()
        backend.ensureConnectedError = WebDAVError.unauthorized

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "user", password: "wrong"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .unauthorized)
    }
}

// MARK: - macOS Metadata Filtering Tests

@Suite struct WebDAVHandlerMetadataFilteringTests {

    @Test func filtersDSStore() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.DS_Store",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
        // Backend should not be called for filtered paths (after auth)
        #expect(backend.getInfoCalls.isEmpty)
    }

    @Test func filtersSpotlight() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.Spotlight-V100",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersTrashes() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.Trashes",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersAppleDoubleAtRoot() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/._Volume",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersContentsSubdirectory() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/MyApp.app/Contents",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersMacOSSubdirectory() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/MyApp.app/MacOS",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func doesNotFilterRegularFiles() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/normal.txt"] = makeFileInfo(href: "/normal.txt", size: 100)
        backend.fileContents["/normal.txt"] = Data("content".utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/normal.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
    }

    @Test func doesNotFilterAppleDoubleInSubfolder() async {
        let backend = TrackingWebDAVBackend()
        // Note: AppleDouble in subfolder is not filtered, it goes to backend
        backend.fileInfos["/folder/._file.txt"] = makeFileInfo(href: "/folder/._file.txt", size: 100)
        backend.fileContents["/folder/._file.txt"] = Data("content".utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder/._file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
    }
}

// MARK: - OPTIONS Tests

@Suite struct WebDAVHandlerOptionsTests {

    @Test func optionsReturnsAllowedMethods() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "OPTIONS",
            uri: "/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let allowHeader = response.headers.first { $0.0 == "Allow" }?.1
        #expect(allowHeader != nil)
        #expect(allowHeader!.contains("GET"))
        #expect(allowHeader!.contains("PUT"))
        #expect(allowHeader!.contains("DELETE"))
        #expect(allowHeader!.contains("PROPFIND"))
        #expect(allowHeader!.contains("PROPPATCH"))
        #expect(allowHeader!.contains("MKCOL"))
        #expect(allowHeader!.contains("COPY"))
        #expect(allowHeader!.contains("MOVE"))
        #expect(allowHeader!.contains("LOCK"))
        #expect(allowHeader!.contains("UNLOCK"))
    }

    @Test func optionsReturnsDAVHeader() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "OPTIONS",
            uri: "/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        let davHeader = response.headers.first { $0.0 == "DAV" }?.1
        #expect(davHeader != nil)
        #expect(davHeader!.contains("1"))
        #expect(davHeader!.contains("2"))
    }

    @Test func optionsReturnsMSAuthorVia() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "OPTIONS",
            uri: "/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        let msHeader = response.headers.first { $0.0 == "MS-Author-Via" }?.1
        #expect(msHeader == "DAV")
    }
}

// MARK: - GET Tests

@Suite struct WebDAVHandlerGetTests {

    @Test func getFile() async {
        let backend = TrackingWebDAVBackend()
        let content = "Hello, WebDAV!"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        #expect(response.body != nil)
        #expect(String(buffer: response.body!) == content)
    }

    @Test func getFileNotFound() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/nonexistent.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func getDirectory() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", displayName: "folder", isDirectory: true),
            makeFileInfo(href: "/folder/file1.txt", displayName: "file1.txt", size: 100),
            makeFileInfo(href: "/folder/file2.txt", displayName: "file2.txt", size: 200)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let contentType = response.headers.first { $0.0 == "Content-Type" }?.1
        #expect(contentType?.contains("text/html") == true)
        let body = String(buffer: response.body!)
        #expect(body.contains("file1.txt"))
        #expect(body.contains("file2.txt"))
    }

    @Test func getDirectoryWithoutTrailingSlash() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", displayName: "folder", isDirectory: true)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let contentLocation = response.headers.first { $0.0 == "Content-Location" }?.1
        #expect(contentLocation == "/folder/")
    }

    @Test func getRangeRequest() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=2-5")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 206)
        #expect(String(buffer: response.body!) == "2345")
        let contentRange = response.headers.first { $0.0 == "Content-Range" }?.1
        #expect(contentRange == "bytes 2-5/10")
    }

    @Test func getRangeOpenEnded() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=7-")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 206)
        #expect(String(buffer: response.body!) == "789")
    }

    @Test func getRangeSuffix() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=-3")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 206)
        #expect(String(buffer: response.body!) == "789")
    }

    @Test func getWithPercentEncodedPath() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/My File.txt"] = makeFileInfo(href: "/My File.txt", size: 5)
        backend.fileContents["/My File.txt"] = Data("hello".utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/My%20File.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
    }
}

// MARK: - HEAD Tests

@Suite struct WebDAVHandlerHeadTests {

    @Test func headFile() async {
        let backend = TrackingWebDAVBackend()
        let modDate = Date(timeIntervalSince1970: 1700000000)
        backend.fileInfos["/test.txt"] = makeFileInfo(
            href: "/test.txt",
            size: 12345,
            modificationDate: modDate
        )

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "HEAD",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        #expect(response.body == nil)
        #expect(response.headers.contains { $0.0 == "Content-Length" && $0.1 == "12345" })
        #expect(response.headers.contains { $0.0 == "Content-Type" })
        #expect(response.headers.contains { $0.0 == "Last-Modified" })
        #expect(response.headers.contains { $0.0 == "ETag" })
    }

    @Test func headDirectory() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "HEAD",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let contentType = response.headers.first { $0.0 == "Content-Type" }?.1
        #expect(contentType == "httpd/unix-directory")
        let contentLocation = response.headers.first { $0.0 == "Content-Location" }?.1
        #expect(contentLocation == "/folder/")
    }

    @Test func headNotFound() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "HEAD",
            uri: "/nonexistent.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }
}

// MARK: - PUT Tests

@Suite struct WebDAVHandlerPutTests {

    @Test func putNewFile() async {
        let backend = TrackingWebDAVBackend()
        backend.writeFileReturnsCreated = true

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("new file content")

        let request = makeRequest(
            method: "PUT",
            uri: "/newfile.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
        #expect(backend.writeFileCalls.count == 1)
        #expect(backend.writeFileCalls[0].path == "/newfile.txt")
        #expect(backend.writeFileCalls[0].data == Data("new file content".utf8))
    }

    @Test func putExistingFile() async {
        let backend = TrackingWebDAVBackend()
        backend.writeFileReturnsCreated = false

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("updated content")

        let request = makeRequest(
            method: "PUT",
            uri: "/existing.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .noContent)
    }
}

// MARK: - DELETE Tests

@Suite struct WebDAVHandlerDeleteTests {

    @Test func deleteFile() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "DELETE",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .noContent)
        #expect(backend.deleteCalls.count == 1)
        #expect(backend.deleteCalls[0] == "/file.txt")
    }

    @Test func deleteNotFound() async {
        let backend = TrackingWebDAVBackend()
        backend.deleteError = WebDAVError.notFound

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "DELETE",
            uri: "/nonexistent.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }
}

// MARK: - MKCOL Tests

@Suite struct WebDAVHandlerMkcolTests {

    @Test func mkcolDirectory() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "MKCOL",
            uri: "/newfolder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
        #expect(backend.createDirectoryCalls.count == 1)
        #expect(backend.createDirectoryCalls[0] == "/newfolder")
    }

    @Test func mkcolWithBody() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("some body content")

        let request = makeRequest(
            method: "MKCOL",
            uri: "/newfolder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .unsupportedMediaType)
        #expect(backend.createDirectoryCalls.isEmpty)
    }

    @Test func mkcolConflict() async {
        let backend = TrackingWebDAVBackend()
        backend.createDirectoryError = WebDAVError.conflict

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "MKCOL",
            uri: "/existing",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .conflict)
    }
}

// MARK: - COPY Tests

@Suite struct WebDAVHandlerCopyTests {

    @Test func copyFile() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)
        backend.copyReturnsCreated = true

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
        #expect(backend.copyCalls.count == 1)
        #expect(backend.copyCalls[0].from == "/source.txt")
        #expect(backend.copyCalls[0].to == "/dest.txt")
    }

    @Test func copyMissingDestination() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badRequest)
    }

    @Test func copyWithOverwrite() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)
        backend.copyReturnsCreated = false

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost"),
                ("Overwrite", "T")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .noContent)
        #expect(backend.copyCalls[0].overwrite == true)
    }

    @Test func copyNoOverwrite() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost"),
                ("Overwrite", "F")
            ]
        )
        _ = await handler.handle(request: request, body: ByteBuffer())

        #expect(backend.copyCalls[0].overwrite == false)
    }

    @Test func copyShallowDirectory() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/srcdir"] = makeFileInfo(href: "/srcdir", isDirectory: true)
        backend.createDirectoryIfNotExistsReturnsCreated = true

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/srcdir",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/destdir"),
                ("Host", "localhost"),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
        #expect(backend.createDirectoryIfNotExistsCalls.count == 1)
        #expect(backend.copyCalls.isEmpty)
    }

    @Test func copyCrossServer() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://otherserver.com/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badGateway)
    }
}

// MARK: - MOVE Tests

@Suite struct WebDAVHandlerMoveTests {

    @Test func moveFile() async {
        let backend = TrackingWebDAVBackend()
        backend.moveReturnsCreated = true

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
        #expect(backend.moveCalls.count == 1)
        #expect(backend.moveCalls[0].from == "/source.txt")
        #expect(backend.moveCalls[0].to == "/dest.txt")
    }

    @Test func moveMissingDestination() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badRequest)
    }

    @Test func moveWithOverwrite() async {
        let backend = TrackingWebDAVBackend()
        backend.moveReturnsCreated = false

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .noContent)
    }
}

// MARK: - PROPFIND Tests

@Suite struct WebDAVHandlerPropfindTests {

    @Test func propfindDepthZero() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 207)
        #expect(backend.listPropertiesCalls[0].depth == 0)
    }

    @Test func propfindDepthOne() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", isDirectory: true),
            makeFileInfo(href: "/folder/file.txt", size: 50)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/folder",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "1")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 207)
        #expect(backend.listPropertiesCalls[0].depth == 1)
        let body = String(buffer: response.body!)
        #expect(body.contains("multistatus"))
        #expect(body.contains("/folder"))
        #expect(body.contains("/folder/file.txt"))
    }

    @Test func propfindDepthInfinity() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/"] = [
            makeFileInfo(href: "/", isDirectory: true)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 207)
        #expect(backend.listPropertiesCalls[0].depth == Int.max)
    }

    @Test func propfindAllprop() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:allprop/>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("resourcetype"))
        #expect(responseBody.contains("getcontentlength"))
        #expect(responseBody.contains("getlastmodified"))
    }

    @Test func propfindPropname() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:propname/>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("resourcetype"))
    }

    @Test func propfindSpecificProps() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:getcontentlength/>
                <D:resourcetype/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("getcontentlength"))
        #expect(responseBody.contains("resourcetype"))
    }

    @Test func propfindNotFound() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/nonexistent",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func propfindNotFoundProperty() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:nonexistentproperty/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("404 Not Found"))
    }
}

// MARK: - PROPPATCH Tests

@Suite struct WebDAVHandlerProppatchTests {

    @Test func proppatchSetDeadProperty() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:custom>custom value</Z:custom>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("200 OK"))
    }

    @Test func proppatchRemoveProperty() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:remove>
                <D:prop>
                    <Z:custom/>
                </D:prop>
            </D:remove>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
    }

    @Test func proppatchProtectedProperty() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:">
            <D:set>
                <D:prop>
                    <D:getcontentlength>999</D:getcontentlength>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("403 Forbidden"))
        #expect(responseBody.contains("cannot-modify-protected-property"))
    }

    @Test func proppatchInvalidBody() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("not valid xml")

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .badRequest)
    }

    @Test func proppatchResourceNotFound() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:custom>value</Z:custom>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/nonexistent.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .notFound)
    }
}

// MARK: - LOCK Tests

@Suite struct WebDAVHandlerLockTests {

    @Test func lockNewResource() async {
        let backend = TrackingWebDAVBackend()
        // Resource doesn't exist - lock should still succeed
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
            <D:owner>Test User</D:owner>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/newfile.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
        let lockToken = response.headers.first { $0.0 == "Lock-Token" }?.1
        #expect(lockToken != nil)
        #expect(lockToken!.contains("opaquelocktoken:"))
    }

    @Test func lockExistingResource() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/existing.txt"] = makeFileInfo(href: "/existing.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/existing.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .ok)
    }

    @Test func lockShared() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:shared/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("shared"))
    }

    @Test func lockWithTimeout() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Timeout", "Second-600")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
    }

    @Test func lockWithInfiniteTimeout() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Timeout", "Infinite")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
    }

    @Test func lockDepthZero() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/folder",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("<D:depth>0</D:depth>"))
    }

    @Test func lockRefresh() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // First, create a lock
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let lockResponse = await handler.handle(request: lockRequest, body: lockBody)
        let lockToken = lockResponse.headers.first { $0.0 == "Lock-Token" }?.1

        // Now refresh
        let refreshRequest = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("If", "(\(lockToken!))")
            ]
        )
        let refreshResponse = await handler.handle(request: refreshRequest, body: ByteBuffer())

        #expect(refreshResponse.status == .ok)
    }

    @Test func lockRefreshWithoutToken() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badRequest)
    }

    @Test func lockInvalidBody() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("not valid xml")

        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        // Malformed XML in LOCK body must be rejected with 400 Bad Request (RFC 4918)
        #expect(response.status == .badRequest)
    }
}

// MARK: - UNLOCK Tests

@Suite struct WebDAVHandlerUnlockTests {

    @Test func unlockSuccess() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // First create a lock
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let lockResponse = await handler.handle(request: lockRequest, body: lockBody)
        let lockToken = lockResponse.headers.first { $0.0 == "Lock-Token" }?.1

        // Now unlock
        let unlockRequest = makeRequest(
            method: "UNLOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Lock-Token", lockToken!)
            ]
        )
        let unlockResponse = await handler.handle(request: unlockRequest, body: ByteBuffer())

        #expect(unlockResponse.status == .noContent)
    }

    @Test func unlockMissingToken() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "UNLOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badRequest)
    }

    @Test func unlockInvalidToken() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "UNLOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Lock-Token", "<opaquelocktoken:invalid-token>")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .conflict)
    }
}

// MARK: - Lock Checking Tests

@Suite struct WebDAVHandlerLockCheckingTests {

    @Test func putLockedResourceWithoutToken() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // First create a lock
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/locked.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Try to PUT without token
        var putBody = ByteBuffer()
        putBody.writeString("content")

        let putRequest = makeRequest(
            method: "PUT",
            uri: "/locked.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let putResponse = await handler.handle(request: putRequest, body: putBody)

        #expect(putResponse.status.code == 423)
    }

    @Test func putLockedResourceWithToken() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // First create a lock
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/locked.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let lockResponse = await handler.handle(request: lockRequest, body: lockBody)
        var lockToken = lockResponse.headers.first { $0.0 == "Lock-Token" }!.1
        // Remove angle brackets
        if lockToken.hasPrefix("<") { lockToken = String(lockToken.dropFirst()) }
        if lockToken.hasSuffix(">") { lockToken = String(lockToken.dropLast()) }

        // PUT with token
        var putBody = ByteBuffer()
        putBody.writeString("content")

        let putRequest = makeRequest(
            method: "PUT",
            uri: "/locked.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("If", "(<\(lockToken)>)")
            ]
        )
        let putResponse = await handler.handle(request: putRequest, body: putBody)

        #expect(putResponse.status == .created)
    }

    @Test func deleteLockedResourceWithoutToken() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Create lock
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/locked.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Try DELETE without token
        let deleteRequest = makeRequest(
            method: "DELETE",
            uri: "/locked.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let deleteResponse = await handler.handle(request: deleteRequest, body: ByteBuffer())

        #expect(deleteResponse.status.code == 423)
    }

    @Test func proppatchLockedResourceWithoutToken() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/locked.txt"] = makeFileInfo(href: "/locked.txt", size: 100)
        let handler = WebDAVHandler(backend: backend)

        // Create lock
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/locked.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Try PROPPATCH without token
        var proppatchBody = ByteBuffer()
        proppatchBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:custom>value</Z:custom>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let proppatchRequest = makeRequest(
            method: "PROPPATCH",
            uri: "/locked.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let proppatchResponse = await handler.handle(request: proppatchRequest, body: proppatchBody)

        #expect(proppatchResponse.status.code == 423)
    }
}

// MARK: - Error Handling Tests

@Suite struct WebDAVHandlerErrorTests {

    @Test func unknownMethod() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "UNKNOWN",
            uri: "/test",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .methodNotAllowed)
    }

    @Test func afpErrorObjectNotFound() async {
        let backend = TrackingWebDAVBackend()
        // Simulate AFP error -5018 (object not found)
        backend.fileInfos["/test.txt"] = nil
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func conflictError() async {
        let backend = TrackingWebDAVBackend()
        backend.copyError = WebDAVError.conflict
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .conflict)
    }

    @Test func preconditionFailedError() async {
        let backend = TrackingWebDAVBackend()
        backend.moveError = WebDAVError.preconditionFailed

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .preconditionFailed)
    }
}

// MARK: - Path Encoding Tests

@Suite struct WebDAVHandlerPathEncodingTests {

    @Test func pathWithQueryString() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 5)
        backend.fileContents["/test.txt"] = Data("hello".utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt?query=value",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        #expect(backend.getInfoCalls[0] == "/test.txt")
    }

    @Test func percentEncodedSpecialChars() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/file with spaces & special.txt"] = makeFileInfo(
            href: "/file with spaces & special.txt",
            size: 5
        )
        backend.fileContents["/file with spaces & special.txt"] = Data("hello".utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/file%20with%20spaces%20%26%20special.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
    }
}

// MARK: - Helper to convert ByteBuffer to String

extension String {
    init(buffer: ByteBuffer) {
        var buf = buffer
        self = buf.readString(length: buf.readableBytes) ?? ""
    }
}

// MARK: - AFP Error Handling Tests

@Suite struct WebDAVHandlerAFPErrorTests {

    @Test func afpErrorAccessDenied() async {
        let backend = TrackingWebDAVBackend()
        // Simulate AFP error -5000 (access denied)
        backend.ensureConnectedError = AFPError.afpError(code: -5000)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .forbidden)
    }

    @Test func afpErrorObjectNotFoundCode5018() async {
        let backend = TrackingWebDAVBackend()
        backend.deleteError = AFPError.afpError(code: -5018)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "DELETE",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func afpErrorParamErrCode5019() async {
        let backend = TrackingWebDAVBackend()
        // -5019 is kFPParamErr -> 400 Bad Request (objectNotFound is -5018)
        backend.deleteError = AFPError.afpError(code: -5019)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "DELETE",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badRequest)
    }

    @Test func afpErrorGenericCode() async {
        let backend = TrackingWebDAVBackend()
        // Any other AFP error code should result in 500
        backend.deleteError = AFPError.afpError(code: -5999)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "DELETE",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .internalServerError)
    }

    @Test func genericErrorHandling() async {
        let backend = TrackingWebDAVBackend()
        // Test generic error handling
        struct CustomError: Error {}
        backend.deleteError = CustomError()

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "DELETE",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .internalServerError)
    }
}

// MARK: - Range Request Edge Cases

@Suite struct WebDAVHandlerRangeEdgeCases {

    @Test func rangeInvalidFormat() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        // Invalid range format (not starting with "bytes=")
        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "invalid=0-5")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Should fall back to full file response
        #expect(response.status == .ok)
        #expect(String(buffer: response.body!) == content)
    }

    @Test func rangeStartBeyondFileSize() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        // Range start beyond file size
        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=100-200")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Unsatisfiable range returns 416 Range Not Satisfiable (RFC 9110 §15.5.17)
        #expect(response.status == .rangeNotSatisfiable)
        #expect(response.headers.first { $0.0 == "Content-Range" }?.1 == "bytes */10")
    }

    @Test func rangeEndGreaterThanStart() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        // Invalid range: start > end
        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=5-3")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Unsatisfiable range (start > end) returns 416 Range Not Satisfiable
        #expect(response.status == .rangeNotSatisfiable)
        #expect(response.headers.first { $0.0 == "Content-Range" }?.1 == "bytes */10")
    }

    @Test func rangeWithInvalidNumbers() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=abc-xyz")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
    }

    @Test func rangeSuffixLargerThanFile() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        // Suffix range larger than file - should return whole file
        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=-100")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 206)
        #expect(String(buffer: response.body!) == content)
    }

    @Test func rangeEndBeyondFileSize() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        // Range end beyond file size - should be clamped
        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=5-100")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 206)
        #expect(String(buffer: response.body!) == "56789")
    }
}

// MARK: - macOS Metadata Filtering Additional Tests

@Suite struct WebDAVHandlerMetadataFilteringAdditionalTests {

    @Test func filtersMetadataNeverIndex() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.metadata_never_index",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersHiddenFile() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.hidden",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersVolumeIcon() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.VolumeIcon.icns",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersFseventsd() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.fseventsd",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersTemporaryItems() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.TemporaryItems",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersQLDisableThumbnails() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.ql_disablethumbnails",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func filtersTimeMachineDoNotPresent() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.com.apple.timemachine.donotpresent",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
    }

    @Test func doesNotFilterContentsAtRoot() async {
        let backend = TrackingWebDAVBackend()
        // Contents at root level (single component) should not be filtered
        backend.fileInfos["/Contents"] = makeFileInfo(href: "/Contents", isDirectory: true)
        backend.listPropertiesResults["/Contents"] = [
            makeFileInfo(href: "/Contents", isDirectory: true)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/Contents",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Root level "Contents" is not filtered
        #expect(response.status == .ok)
    }

    @Test func emptyPathReturnsEmptyFilename() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/"] = makeFileInfo(href: "/", isDirectory: true)
        backend.listPropertiesResults["/"] = [
            makeFileInfo(href: "/", displayName: "", isDirectory: true)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
    }
}

// MARK: - Directory Listing Tests

@Suite struct WebDAVHandlerDirectoryListingTests {

    @Test func directoryListingWithParentLink() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/subfolder"] = makeFileInfo(href: "/subfolder", isDirectory: true)
        backend.listPropertiesResults["/subfolder"] = [
            makeFileInfo(href: "/subfolder", displayName: "subfolder", isDirectory: true),
            makeFileInfo(href: "/subfolder/file.txt", displayName: "file.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/subfolder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let body = String(buffer: response.body!)
        #expect(body.contains(".."))  // Parent link
    }

    @Test func directoryListingAtRoot() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/"] = makeFileInfo(href: "/", isDirectory: true)
        backend.listPropertiesResults["/"] = [
            makeFileInfo(href: "/", displayName: "", isDirectory: true),
            makeFileInfo(href: "/file.txt", displayName: "file.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let body = String(buffer: response.body!)
        #expect(!body.contains(".."))  // No parent link at root
    }

    @Test func directoryListingEmptyPath() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/"] = makeFileInfo(href: "/", isDirectory: true)
        backend.listPropertiesResults["/"] = [
            makeFileInfo(href: "/", displayName: "", isDirectory: true)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
    }

    @Test func formatSizeBytes() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", isDirectory: true),
            makeFileInfo(href: "/folder/tiny.txt", displayName: "tiny.txt", size: 500)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        let body = String(buffer: response.body!)
        #expect(body.contains("500 B"))
    }

    @Test func formatSizeKB() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", isDirectory: true),
            makeFileInfo(href: "/folder/medium.txt", displayName: "medium.txt", size: 2048)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        let body = String(buffer: response.body!)
        #expect(body.contains("KB"))
    }

    @Test func formatSizeMB() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", isDirectory: true),
            makeFileInfo(href: "/folder/large.bin", displayName: "large.bin", size: 5 * 1024 * 1024)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        let body = String(buffer: response.body!)
        #expect(body.contains("MB"))
    }

    @Test func formatSizeGB() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", isDirectory: true),
            makeFileInfo(href: "/folder/huge.bin", displayName: "huge.bin", size: 2 * 1024 * 1024 * 1024)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        let body = String(buffer: response.body!)
        #expect(body.contains("GB"))
    }
}

// MARK: - Lock Conflict Tests

@Suite struct WebDAVHandlerLockConflictTests {

    @Test func lockConflictExclusive() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Create first lock
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest1 = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest1, body: lockBody)

        // Try to create second lock on same resource
        var lockBody2 = ByteBuffer()
        lockBody2.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest2 = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: lockRequest2, body: lockBody2)

        #expect(response.status.code == 423)
    }

    @Test func lockRefreshNonExistent() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Try to refresh non-existent lock
        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("If", "(<opaquelocktoken:nonexistent-token>)")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .preconditionFailed)
    }

    @Test func mkcollLockedResource() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Create lock on parent
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/folder",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "infinity")
            ]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Try to MKCOL without token (child of locked folder)
        let mkcolRequest = makeRequest(
            method: "MKCOL",
            uri: "/folder/subfolder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: mkcolRequest, body: ByteBuffer())

        #expect(response.status.code == 423)
    }
}

// MARK: - COPY/MOVE Lock Tests

@Suite struct WebDAVHandlerCopyMoveLockTests {

    @Test func copyLockedDestination() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        // Lock destination
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/dest.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Try to copy to locked destination
        let copyRequest = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: copyRequest, body: ByteBuffer())

        #expect(response.status.code == 423)
    }

    @Test func moveLockedDestination() async {
        let backend = TrackingWebDAVBackend()

        let handler = WebDAVHandler(backend: backend)

        // Lock destination
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/dest.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Try to move to locked destination
        let moveRequest = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: moveRequest, body: ByteBuffer())

        #expect(response.status.code == 423)
    }

    @Test func moveLockedSource() async {
        let backend = TrackingWebDAVBackend()

        let handler = WebDAVHandler(backend: backend)

        // Lock source
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/source.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Try to move locked source without token
        let moveRequest = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: moveRequest, body: ByteBuffer())

        #expect(response.status.code == 423)
    }
}

// MARK: - PROPPATCH Advanced Tests

@Suite struct WebDAVHandlerProppatchAdvancedTests {

    @Test func proppatchRemoveProtectedProperty() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:">
            <D:remove>
                <D:prop>
                    <D:getcontentlength/>
                </D:prop>
            </D:remove>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("403 Forbidden"))
    }

    @Test func proppatchMixedSuccessAndFailure() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:custom>value</Z:custom>
                    <D:getcontentlength>999</D:getcontentlength>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        // Failed dependency for the successful one due to atomic failure
        #expect(responseBody.contains("424 Failed Dependency") || responseBody.contains("403 Forbidden"))
    }

    @Test func proppatchAppleExtendedAttribute() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        // Base64 encoded "test data"
        let base64Data = Data("test data".utf8).base64EncodedString()

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <propertyupdate xmlns="DAV:" xmlns:A="http://www.apple.com/webdav_fs/props/">
            <set>
                <prop>
                    <A:com.apple.FinderInfo>\(base64Data)</A:com.apple.FinderInfo>
                </prop>
            </set>
        </propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        #expect(backend.setAppleExtendedAttributeCalls.count == 1)
    }

    @Test func proppatchAppleExtendedAttributeNonBase64() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        // Non-base64 value should fall back to UTF-8 bytes
        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <propertyupdate xmlns="DAV:" xmlns:A="http://www.apple.com/webdav_fs/props/">
            <set>
                <prop>
                    <A:com.apple.FinderInfo>plain text value</A:com.apple.FinderInfo>
                </prop>
            </set>
        </propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        #expect(backend.setAppleExtendedAttributeCalls.count == 1)
        // Should be plain text as UTF-8 bytes
        if backend.setAppleExtendedAttributeCalls.count > 0 {
            #expect(backend.setAppleExtendedAttributeCalls[0].value == Data("plain text value".utf8))
        }
    }
}

// MARK: - PROPFIND Advanced Tests

@Suite struct WebDAVHandlerPropfindAdvancedTests {

    @Test func propfindWithDeadProperties() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        // First, set a dead property
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        var proppatchBody = ByteBuffer()
        proppatchBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:custom>my value</Z:custom>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let proppatchRequest = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: proppatchRequest, body: proppatchBody)

        // Now do PROPFIND for allprop
        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 207)
        let body = String(buffer: response.body!)
        #expect(body.contains("my value"))
    }

    @Test func propfindLockDiscovery() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        // Create a lock first
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
            <D:owner>Test Owner</D:owner>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: lockRequest, body: lockBody)

        // Request lockdiscovery property
        var propfindBody = ByteBuffer()
        propfindBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:lockdiscovery/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: propfindBody)

        #expect(response.status.code == 207)
        let body = String(buffer: response.body!)
        #expect(body.contains("activelock"))
        #expect(body.contains("Test Owner"))
    }

    @Test func propfindSupportedlock() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:supportedlock/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("lockentry"))
        #expect(responseBody.contains("exclusive"))
        #expect(responseBody.contains("shared"))
    }

    @Test func propfindCustomNamespaceProperty() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:" xmlns:Z="http://custom.example.com/">
            <D:prop>
                <Z:myprop/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("404 Not Found"))
    }
}

// MARK: - Timeout Parsing Tests

@Suite struct WebDAVHandlerTimeoutTests {

    @Test func parseTimeoutInfinite() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Timeout", "infinite")  // lowercase
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
    }

    @Test func parseTimeoutInvalidFormat() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let request = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Timeout", "InvalidTimeout")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        // Should use default timeout
        #expect(response.status == .created)
    }
}

// MARK: - Destination Validation Tests

@Suite struct WebDAVHandlerDestinationValidationTests {

    @Test func destinationWithPort() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost:8080/dest.txt"),
                ("Host", "localhost:8080")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
    }

    @Test func destinationWithStandardPort() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost:80/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
    }

    @Test func destinationCrossServerWithPort() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://otherhost:8080/dest.txt"),
                ("Host", "localhost:8080")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badGateway)
    }

    @Test func moveInvalidDestinationURL() async {
        let backend = TrackingWebDAVBackend()

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "::not-a-url::")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .badRequest)
    }
}

// MARK: - Lock Token Parsing Tests

@Suite struct WebDAVHandlerLockTokenParsingTests {

    @Test func parseLockTokenWithBrackets() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Create a lock first
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let lockResponse = await handler.handle(request: lockRequest, body: lockBody)
        let lockToken = lockResponse.headers.first { $0.0 == "Lock-Token" }!.1

        // UNLOCK with brackets in token
        let unlockRequest = makeRequest(
            method: "UNLOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Lock-Token", lockToken)  // Already has brackets
            ]
        )
        let response = await handler.handle(request: unlockRequest, body: ByteBuffer())

        #expect(response.status == .noContent)
    }

    @Test func parseLockTokenWithoutBrackets() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Create a lock first
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest = makeRequest(
            method: "LOCK",
            uri: "/file.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let lockResponse = await handler.handle(request: lockRequest, body: lockBody)
        var lockToken = lockResponse.headers.first { $0.0 == "Lock-Token" }!.1
        // Remove brackets
        if lockToken.hasPrefix("<") { lockToken = String(lockToken.dropFirst()) }
        if lockToken.hasSuffix(">") { lockToken = String(lockToken.dropLast()) }

        // UNLOCK without brackets in token
        let unlockRequest = makeRequest(
            method: "UNLOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Lock-Token", lockToken)  // No brackets
            ]
        )
        let response = await handler.handle(request: unlockRequest, body: ByteBuffer())

        #expect(response.status == .noContent)
    }
}

// MARK: - URL Encoding Tests

@Suite struct WebDAVHandlerURLEncodingTests {

    @Test func propfindEncodesSpecialCharsInHref() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", isDirectory: true),
            makeFileInfo(href: "/folder/file with spaces.txt", displayName: "file with spaces.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/folder",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "1")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status.code == 207)
        let body = String(buffer: response.body!)
        // Should be percent-encoded in href
        #expect(body.contains("%20"))
    }

    @Test func directoryListingEncodesHrefs() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", isDirectory: true),
            makeFileInfo(href: "/folder/file&special<>.txt", displayName: "file&special<>.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let body = String(buffer: response.body!)
        // Should escape XML special chars
        #expect(body.contains("&amp;") || body.contains("&lt;") || body.contains("&gt;"))
    }
}

// MARK: - COPY Shallow Directory Tests

@Suite struct WebDAVHandlerCopyShallowTests {

    @Test func copyShallowDirectoryNoOverwrite() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/srcdir"] = makeFileInfo(href: "/srcdir", isDirectory: true)
        backend.createDirectoryIfNotExistsReturnsCreated = false

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/srcdir",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/destdir"),
                ("Host", "localhost"),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .noContent)
    }
}

// MARK: - HEAD Directory with Trailing Slash Tests

@Suite struct WebDAVHandlerHeadDirectoryTests {

    @Test func headDirectoryWithTrailingSlash() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "HEAD",
            uri: "/folder/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        // No Content-Location needed when request URI already has trailing slash
        let contentLocation = response.headers.first { $0.0 == "Content-Location" }?.1
        #expect(contentLocation == nil)
    }
}

// MARK: - GET Large File Warning Tests

@Suite struct WebDAVHandlerLargeFileTests {

    @Test func getLargeFileLogsWarning() async {
        let backend = TrackingWebDAVBackend()
        // Create a "large" file (> 100KB)
        let largeContent = String(repeating: "x", count: 150_000)
        backend.fileInfos["/large.bin"] = makeFileInfo(href: "/large.bin", size: 150_000)
        backend.fileContents["/large.bin"] = Data(largeContent.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/large.bin",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        // File should still be returned
        #expect(response.body?.readableBytes == 150_000)
    }
}

// MARK: - UNLOCK Error Tests

@Suite struct WebDAVHandlerUnlockErrorTests {

    @Test func unlockInternalError() async {
        // This is hard to test directly since lock manager doesn't have
        // a mechanism to inject errors. We test the normal conflict path.
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "UNLOCK",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Lock-Token", "<opaquelocktoken:some-invalid-token>")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .conflict)
    }
}

// MARK: - GET Directory With Trailing Slash Tests

@Suite struct WebDAVHandlerGetDirectoryTrailingSlashTests {

    @Test func getDirectoryWithTrailingSlash() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder"] = makeFileInfo(href: "/folder", isDirectory: true)
        backend.listPropertiesResults["/folder"] = [
            makeFileInfo(href: "/folder", displayName: "folder", isDirectory: true)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder/",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        // No Content-Location header when request URI already has trailing slash
        let contentLocation = response.headers.first { $0.0 == "Content-Location" }?.1
        #expect(contentLocation == nil)
    }
}

// MARK: - Additional macOS Metadata Filtering Tests

@Suite struct WebDAVHandlerMetadataFilteringExtendedTests {

    @Test func filtersMetadataNeverIndexUnlessRootfs() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.metadata_never_index_unless_rootfs",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
        #expect(backend.getInfoCalls.isEmpty)
    }

    @Test func filtersMetadataDirectScopeOnly() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.metadata_direct_scope_only",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
        #expect(backend.getInfoCalls.isEmpty)
    }

    @Test func filtersQLDisableCache() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/.ql_disablecache",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .notFound)
        #expect(backend.getInfoCalls.isEmpty)
    }

    @Test func filtersDSStoreInSubfolder() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/folder/.DS_Store"] = makeFileInfo(href: "/folder/.DS_Store", size: 100)
        backend.fileContents["/folder/.DS_Store"] = Data("content".utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/folder/.DS_Store",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // DS_Store is filtered at any level per the macOSSystemFiles set
        #expect(response.status == .notFound)
        // Backend should not be called since metadata is filtered early
        #expect(backend.getInfoCalls.isEmpty)
    }
}

// MARK: - Range Request Edge Cases Extended

@Suite struct WebDAVHandlerRangeEdgeCasesExtended {

    @Test func rangeWithNoHyphen() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        // Range with no hyphen at all
        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=5")  // Invalid - no hyphen
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Invalid syntax (no hyphen) falls back to full file
        #expect(response.status == .ok)
        #expect(String(buffer: response.body!) == content)
    }

    @Test func rangeSuffixWithInvalidNumber() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=-abc")  // Invalid suffix
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Invalid falls back to full file
        #expect(response.status == .ok)
    }

    @Test func rangeOpenEndedWithInvalidStart() async {
        let backend = TrackingWebDAVBackend()
        let content = "0123456789"
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: UInt64(content.count))
        backend.fileContents["/test.txt"] = Data(content.utf8)

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Range", "bytes=abc-")  // Invalid start
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Invalid falls back to full file
        #expect(response.status == .ok)
    }
}

// MARK: - PROPFIND Propname with Dead Properties Tests

@Suite struct WebDAVHandlerPropfindPropnameDeadPropertiesTests {

    @Test func propnameIncludesDeadProperties() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        // First, set a dead property via PROPPATCH
        var proppatchBody = ByteBuffer()
        proppatchBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:myprop>test value</Z:myprop>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let proppatchRequest = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: proppatchRequest, body: proppatchBody)

        // Now do PROPFIND with propname
        var propfindBody = ByteBuffer()
        propfindBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:propname/>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: propfindBody)

        #expect(response.status.code == 207)
        let body = String(buffer: response.body!)
        // Should include the dead property name
        #expect(body.contains("myprop"))
        #expect(body.contains("http://example.com/ns/"))
    }
}

// MARK: - PROPPATCH Apple Extended Attribute Error Tests

@Suite struct WebDAVHandlerProppatchAppleXattrErrorTests {

    @Test func proppatchAppleXattrBackendError() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        // Make setAppleExtendedAttribute throw an error
        final class FailingBackend: TrackingWebDAVBackend, @unchecked Sendable {
            override func setAppleExtendedAttribute(path: String, name: String, value: Data) async throws {
                throw WebDAVError.conflict
            }
        }

        let failingBackend = FailingBackend()
        failingBackend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: failingBackend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <propertyupdate xmlns="DAV:" xmlns:A="http://www.apple.com/webdav_fs/props/">
            <set>
                <prop>
                    <A:com.apple.FinderInfo>dGVzdA==</A:com.apple.FinderInfo>
                </prop>
            </set>
        </propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        // Should report conflict for the Apple xattr
        #expect(responseBody.contains("409 Conflict") || responseBody.contains("424 Failed Dependency"))
    }
}

// MARK: - MOVE Property Transfer Tests

@Suite struct WebDAVHandlerMovePropertyTests {

    @Test func moveTransfersProperties() async {
        let backend = TrackingWebDAVBackend()
        backend.moveReturnsCreated = true
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        // First set a dead property on source
        var proppatchBody = ByteBuffer()
        proppatchBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:custom>property value</Z:custom>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let proppatchRequest = makeRequest(
            method: "PROPPATCH",
            uri: "/source.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: proppatchRequest, body: proppatchBody)

        // Now move the file
        let moveRequest = makeRequest(
            method: "MOVE",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let moveResponse = await handler.handle(request: moveRequest, body: ByteBuffer())

        #expect(moveResponse.status == .created)

        // Verify the property was moved by doing PROPFIND on destination
        backend.listPropertiesResults["/dest.txt"] = [
            makeFileInfo(href: "/dest.txt", size: 100)
        ]

        let propfindRequest = makeRequest(
            method: "PROPFIND",
            uri: "/dest.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let propfindResponse = await handler.handle(request: propfindRequest, body: ByteBuffer())

        let body = String(buffer: propfindResponse.body!)
        #expect(body.contains("property value"))
    }
}

// MARK: - PROPFIND Request Specific Properties Tests

@Suite struct WebDAVHandlerPropfindSpecificPropertiesTests {

    @Test func propfindRequestsGetetag() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:getetag/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("getetag"))
        #expect(responseBody.contains("200 OK"))
    }

    @Test func propfindRequestsDisplayname() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/myfile.txt"] = [
            makeFileInfo(href: "/myfile.txt", displayName: "myfile.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:displayname/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/myfile.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("displayname"))
        #expect(responseBody.contains("myfile.txt"))
    }

    @Test func propfindRequestsCreationdate() async {
        let backend = TrackingWebDAVBackend()
        let creationDate = Date(timeIntervalSince1970: 1704067200)
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100, creationDate: creationDate)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:creationdate/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("creationdate"))
        #expect(responseBody.contains("2024"))  // ISO8601 date
    }

    @Test func propfindRequestsGetcontenttype() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:getcontenttype/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("getcontenttype"))
        #expect(responseBody.contains("application/octet-stream"))
    }

    @Test func propfindRequestsGetlastmodified() async {
        let backend = TrackingWebDAVBackend()
        let modDate = Date(timeIntervalSince1970: 1704067200)
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100, modificationDate: modDate)
        ]

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:getlastmodified/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("getlastmodified"))
    }

    @Test func propfindRequestsDeadPropertyThatExists() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        // First set a dead property
        var proppatchBody = ByteBuffer()
        proppatchBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://custom.ns/">
            <D:set>
                <D:prop>
                    <Z:customProp>custom value here</Z:customProp>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let proppatchRequest = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: proppatchRequest, body: proppatchBody)

        // Now request that specific dead property
        var propfindBody = ByteBuffer()
        propfindBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:" xmlns:Z="http://custom.ns/">
            <D:prop>
                <Z:customProp/>
            </D:prop>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: propfindBody)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        // Now works correctly - PropfindRequestParser properly resolves namespace declarations
        #expect(responseBody.contains("custom value here"))
        #expect(responseBody.contains("200 OK"))
    }
}

// MARK: - PROPFIND Allprop with Include Tests

@Suite struct WebDAVHandlerPropfindAllpropIncludeTests {

    @Test func propfindAllpropWithInclude() async {
        let backend = TrackingWebDAVBackend()
        backend.listPropertiesResults["/test.txt"] = [
            makeFileInfo(href: "/test.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        // Allprop with include (RFC 4918 section 9.1)
        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
            <D:allprop/>
            <D:include>
                <D:lockdiscovery/>
                <D:supportedlock/>
            </D:include>
        </D:propfind>
        """)

        let request = makeRequest(
            method: "PROPFIND",
            uri: "/test.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("lockdiscovery"))
        #expect(responseBody.contains("supportedlock"))
    }
}

// MARK: - Non-AFP Error Handling Tests

@Suite struct WebDAVHandlerNonAFPErrorTests {

    @Test func afpErrorNonMatchingPattern() async {
        // Test AFPError that doesn't match the .afpError pattern
        final class ErrorBackend: TrackingWebDAVBackend, @unchecked Sendable {
            override func delete(path: String) async throws {
                // Throw an AFPError that isn't the afpError case
                throw AFPError.protocolError("test error")
            }
        }

        let errorBackend = ErrorBackend()
        let handler = WebDAVHandler(backend: errorBackend)

        let request = makeRequest(
            method: "DELETE",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        // Should fall through to generic error handling
        #expect(response.status == .internalServerError)
    }
}

// MARK: - COPY Deep Directory Tests

@Suite struct WebDAVHandlerCopyDeepTests {

    @Test func copyDeepDirectory() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/srcdir"] = makeFileInfo(href: "/srcdir", isDirectory: true)
        backend.copyReturnsCreated = true

        let handler = WebDAVHandler(backend: backend)

        // Default depth is infinity for COPY
        let request = makeRequest(
            method: "COPY",
            uri: "/srcdir",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/destdir"),
                ("Host", "localhost")
                // No Depth header = infinity
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
        // Should use copy, not createDirectoryIfNotExists
        #expect(backend.copyCalls.count == 1)
        #expect(backend.createDirectoryIfNotExistsCalls.isEmpty)
    }

    @Test func copyWithExplicitDepthInfinity() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/srcdir"] = makeFileInfo(href: "/srcdir", isDirectory: true)
        backend.copyReturnsCreated = true

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "COPY",
            uri: "/srcdir",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/destdir"),
                ("Host", "localhost"),
                ("Depth", "infinity")
            ]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .created)
        #expect(backend.copyCalls.count == 1)
    }
}

// MARK: - Lock Depth Infinity Tests

@Suite struct WebDAVHandlerLockDepthTests {

    @Test func lockDepthInfinity() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        // Depth infinity (default or explicit)
        let request = makeRequest(
            method: "LOCK",
            uri: "/folder",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "infinity")
            ]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status == .created)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("<D:depth>infinity</D:depth>"))
    }
}

// MARK: - If Header Parsing Tests

@Suite struct WebDAVHandlerIfHeaderTests {

    @Test func ifHeaderWithMultipleTokens() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // Create two locks on different resources
        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:shared/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest1 = makeRequest(
            method: "LOCK",
            uri: "/file1.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let lockResponse1 = await handler.handle(request: lockRequest1, body: lockBody)
        var token1 = lockResponse1.headers.first { $0.0 == "Lock-Token" }!.1
        if token1.hasPrefix("<") { token1 = String(token1.dropFirst()) }
        if token1.hasSuffix(">") { token1 = String(token1.dropLast()) }

        var lockBody2 = ByteBuffer()
        lockBody2.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:shared/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRequest2 = makeRequest(
            method: "LOCK",
            uri: "/file1.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let lockResponse2 = await handler.handle(request: lockRequest2, body: lockBody2)
        var token2 = lockResponse2.headers.first { $0.0 == "Lock-Token" }!.1
        if token2.hasPrefix("<") { token2 = String(token2.dropFirst()) }
        if token2.hasSuffix(">") { token2 = String(token2.dropLast()) }

        // Try to write with multiple tokens in If header
        var putBody = ByteBuffer()
        putBody.writeString("content")

        let putRequest = makeRequest(
            method: "PUT",
            uri: "/file1.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("If", "(<\(token1)>) (<\(token2)>)")
            ]
        )
        let putResponse = await handler.handle(request: putRequest, body: putBody)

        #expect(putResponse.status == .created)
    }

    @Test func ifHeaderWithNoMatch() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        // If header with invalid token format should return empty set
        let putRequest = makeRequest(
            method: "PUT",
            uri: "/file.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("If", "(not-a-valid-token)")  // Wrong format
            ]
        )

        var putBody = ByteBuffer()
        putBody.writeString("content")

        let response = await handler.handle(request: putRequest, body: putBody)

        // No lock on file, so PUT should succeed
        #expect(response.status == .created)
    }
}

// MARK: - Directory Listing Parent Path Tests

@Suite struct WebDAVHandlerDirectoryListingParentTests {

    @Test func directoryListingParentLinkFormat() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/deep/nested/folder"] = makeFileInfo(href: "/deep/nested/folder", isDirectory: true)
        backend.listPropertiesResults["/deep/nested/folder"] = [
            makeFileInfo(href: "/deep/nested/folder", displayName: "folder", isDirectory: true),
            makeFileInfo(href: "/deep/nested/folder/file.txt", displayName: "file.txt", size: 100)
        ]

        let handler = WebDAVHandler(backend: backend)

        let request = makeRequest(
            method: "GET",
            uri: "/deep/nested/folder",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: ByteBuffer())

        #expect(response.status == .ok)
        let body = String(buffer: response.body!)
        // Parent link should go to /deep/nested
        #expect(body.contains("/deep/nested"))
        #expect(body.contains(".."))
    }
}

// MARK: - PROPPATCH Multiple Properties Same Namespace Tests

@Suite struct WebDAVHandlerProppatchMultiplePropertiesTests {

    @Test func proppatchMultiplePropertiesSameRequest() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:prop1>value1</Z:prop1>
                    <Z:prop2>value2</Z:prop2>
                    <Z:prop3>value3</Z:prop3>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
        let responseBody = String(buffer: response.body!)
        #expect(responseBody.contains("200 OK"))
    }

    @Test func proppatchSetAndRemoveInSameRequest() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/test.txt"] = makeFileInfo(href: "/test.txt", size: 100)

        let handler = WebDAVHandler(backend: backend)

        // First set a property
        var setupBody = ByteBuffer()
        setupBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:toremove>will be removed</Z:toremove>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let setupRequest = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: setupRequest, body: setupBody)

        // Now set and remove in same request
        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:newprop>new value</Z:newprop>
                </D:prop>
            </D:set>
            <D:remove>
                <D:prop>
                    <Z:toremove/>
                </D:prop>
            </D:remove>
        </D:propertyupdate>
        """)

        let request = makeRequest(
            method: "PROPPATCH",
            uri: "/test.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        let response = await handler.handle(request: request, body: body)

        #expect(response.status.code == 207)
    }
}

// MARK: - COPY Property Copy Tests

@Suite struct WebDAVHandlerCopyPropertyTests {

    @Test func copyAlsoCopiesDeadProperties() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/source.txt"] = makeFileInfo(href: "/source.txt", size: 100)
        backend.copyReturnsCreated = true

        let handler = WebDAVHandler(backend: backend)

        // First set a dead property on source
        var proppatchBody = ByteBuffer()
        proppatchBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:Z="http://example.com/ns/">
            <D:set>
                <D:prop>
                    <Z:mycustom>copied value</Z:mycustom>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let proppatchRequest = makeRequest(
            method: "PROPPATCH",
            uri: "/source.txt",
            headers: [("Authorization", basicAuth(username: "u", password: "p"))]
        )
        _ = await handler.handle(request: proppatchRequest, body: proppatchBody)

        // Copy the file
        let copyRequest = makeRequest(
            method: "COPY",
            uri: "/source.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Destination", "http://localhost/dest.txt"),
                ("Host", "localhost")
            ]
        )
        let copyResponse = await handler.handle(request: copyRequest, body: ByteBuffer())

        #expect(copyResponse.status == .created)

        // Verify property was copied
        backend.listPropertiesResults["/dest.txt"] = [
            makeFileInfo(href: "/dest.txt", size: 100)
        ]

        let propfindRequest = makeRequest(
            method: "PROPFIND",
            uri: "/dest.txt",
            headers: [
                ("Authorization", basicAuth(username: "u", password: "p")),
                ("Depth", "0")
            ]
        )
        let propfindResponse = await handler.handle(request: propfindRequest, body: ByteBuffer())

        let body = String(buffer: propfindResponse.body!)
        #expect(body.contains("copied value"))
    }
}
