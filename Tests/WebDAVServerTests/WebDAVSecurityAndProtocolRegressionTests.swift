// WebDAVSecurityAndProtocolRegressionTests.swift
// WebDAVServerTests
//
// Security and protocol regression tests for Wave 4 remediation

import Foundation
import Testing
import NIOCore
import NIOEmbedded
import NIOHTTP1
import AFPProtocol
@testable import WebDAVServer

@Suite("WebDAV Security & Protocol Regressions", .serialized)
struct WebDAVSecurityAndProtocolRegressionTests {

    private func makeRequest(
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
            method: .RAW(value: method),
            uri: uri,
            headers: httpHeaders
        )
    }

    private func basicAuth(_ user: String, _ pass: String) -> String {
        "Basic " + Data("\(user):\(pass)".utf8).base64EncodedString()
    }

    // MARK: - Path Traversal & Canonicalization

    @Test func canonicalizeRejectsTraversalAndNullAndEncodedSlash() {
        let badURIs = [
            "/../etc/passwd",
            "/vol/%2e%2e/secret",
            "/vol/a/%2e/b",
            "/vol/a%2fb",
            "/vol/a%2Fb",
            "/vol/file%00.txt",
            "/vol/file\0.txt",
            "/vol/._.",
            "/vol/._.."
        ]

        for uri in badURIs {
            #expect(throws: WebDAVError.self) {
                _ = try WebDAVPath.canonicalizeURI(uri)
            }
        }
    }

    @Test func canonicalizeAcceptsValidEncodedNames() throws {
        #expect(try WebDAVPath.canonicalizeURI("/Vol/My%20File%20%231.txt?foo=bar") == "/Vol/My File #1.txt")
        #expect(try WebDAVPath.canonicalizeURI("/") == "/")
        #expect(try WebDAVPath.canonicalizeURI("/Vol/Sub/") == "/Vol/Sub")
    }

    // MARK: - Auth Before Metadata Filtering & .app Scoping

    @Test func unauthenticatedMetadataProbeReturns401Not404() async {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)

        let req = makeRequest(method: "PROPFIND", uri: "/.DS_Store")
        let res = await handler.handle(request: req, body: ByteBuffer())
        #expect(res.status == .unauthorized)
    }

    @Test func nonBundleContentsDirectoryIsNotFiltered() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/Vol/Contents"] = WebDAVFileInfo(
            href: "/Vol/Contents",
            displayName: "Contents",
            isDirectory: true,
            size: 0,
            modificationDate: Date()
        )
        let handler = WebDAVHandler(backend: backend)

        let req = makeRequest(
            method: "HEAD",
            uri: "/Vol/Contents",
            headers: [("Authorization", basicAuth("u", "p"))]
        )
        let res = await handler.handle(request: req, body: ByteBuffer())
        #expect(res.status == .ok)
    }

    // MARK: - 423 Locked Never Leaks Lock Tokens

    @Test func locked423ResponseDoesNotLeakLockToken() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/secret.txt"] = WebDAVFileInfo(
            href: "/secret.txt",
            displayName: "secret.txt",
            isDirectory: false,
            size: 5,
            modificationDate: Date()
        )
        let handler = WebDAVHandler(backend: backend)

        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)

        let lockRes = await handler.handle(
            request: makeRequest(
                method: "LOCK",
                uri: "/secret.txt",
                headers: [("Authorization", basicAuth("u", "p"))]
            ),
            body: lockBody
        )
        #expect(lockRes.status == .ok)
        let rawToken = lockRes.headers.first { $0.0 == "Lock-Token" }!.1
        let bareToken = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))

        // Attempt PUT without lock token
        var putBody = ByteBuffer()
        putBody.writeString("hacked")
        let putRes = await handler.handle(
            request: makeRequest(
                method: "PUT",
                uri: "/secret.txt",
                headers: [("Authorization", basicAuth("u", "p"))]
            ),
            body: putBody
        )
        #expect(putRes.status.code == 423)
        let errXML = putRes.body.map { String(buffer: $0) } ?? ""
        #expect(!errXML.contains(bareToken))
        #expect(errXML.contains("/secret.txt"))
    }

    // MARK: - AppleDouble Sidecar & Descendant Lock Enforcement

    @Test func appleDoubleWriteBlockedWhenRealFileIsLocked() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/Vol/doc.txt"] = WebDAVFileInfo(
            href: "/Vol/doc.txt",
            displayName: "doc.txt",
            isDirectory: false,
            size: 4,
            modificationDate: Date()
        )
        let handler = WebDAVHandler(backend: backend)

        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)
        let lockRes = await handler.handle(
            request: makeRequest(
                method: "LOCK",
                uri: "/Vol/doc.txt",
                headers: [("Authorization", basicAuth("u", "p"))]
            ),
            body: lockBody
        )
        #expect(lockRes.status == .ok)

        var putBody = ByteBuffer()
        putBody.writeBytes([0x00, 0x05, 0x16, 0x07])
        let putRes = await handler.handle(
            request: makeRequest(
                method: "PUT",
                uri: "/Vol/._doc.txt",
                headers: [("Authorization", basicAuth("u", "p"))]
            ),
            body: putBody
        )
        #expect(putRes.status.code == 423)
    }

    @Test func deleteDirectoryBlockedByLockedDescendant() async {
        let backend = TrackingWebDAVBackend()
        backend.fileInfos["/Vol/dir"] = WebDAVFileInfo(href: "/Vol/dir", displayName: "dir", isDirectory: true, size: 0, modificationDate: Date())
        backend.fileInfos["/Vol/dir/child.txt"] = WebDAVFileInfo(href: "/Vol/dir/child.txt", displayName: "child.txt", isDirectory: false, size: 1, modificationDate: Date())
        let handler = WebDAVHandler(backend: backend)

        var lockBody = ByteBuffer()
        lockBody.writeString("""
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """)
        _ = await handler.handle(
            request: makeRequest(
                method: "LOCK",
                uri: "/Vol/dir/child.txt",
                headers: [("Authorization", basicAuth("u", "p"))]
            ),
            body: lockBody
        )

        let delRes = await handler.handle(
            request: makeRequest(
                method: "DELETE",
                uri: "/Vol/dir",
                headers: [("Authorization", basicAuth("u", "p"))]
            ),
            body: ByteBuffer()
        )
        #expect(delRes.status.code == 423)
    }

    // MARK: - Atomic PROPPATCH Rollback & Safe XML Parsing (No XXE)

    @Test func proppatchIsAtomicWhenProtectedPropertyFails() async {
        let backend = TrackingWebDAVBackend()
        let itemInfo = WebDAVFileInfo(href: "/item.txt", displayName: "item.txt", isDirectory: false, size: 1, modificationDate: Date())
        backend.fileInfos["/item.txt"] = itemInfo
        backend.listPropertiesResults["/item.txt"] = [itemInfo]
        let handler = WebDAVHandler(backend: backend)

        var body = ByteBuffer()
        body.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:C="http://example.com/ns">
            <D:set>
                <D:prop>
                    <C:author>Alice</C:author>
                    <D:getcontentlength>999</D:getcontentlength>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """)

        let res = await handler.handle(
            request: makeRequest(
                method: "PROPPATCH",
                uri: "/item.txt",
                headers: [("Authorization", basicAuth("u", "p"))]
            ),
            body: body
        )
        #expect(res.status.code == 207)
        let xml = String(buffer: res.body!)
        #expect(xml.contains("403 Forbidden"))
        #expect(xml.contains("424 Failed Dependency"))

        // Verify C:author was rolled back and NOT persisted
        var propfindBody = ByteBuffer()
        propfindBody.writeString("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:" xmlns:C="http://example.com/ns">
            <D:prop><C:author/></D:prop>
        </D:propfind>
        """)
        let pfRes = await handler.handle(
            request: makeRequest(
                method: "PROPFIND",
                uri: "/item.txt",
                headers: [("Authorization", basicAuth("u", "p")), ("Depth", "0")]
            ),
            body: propfindBody
        )
        let pfXML = String(buffer: pfRes.body!)
        #expect(!pfXML.contains("Alice"))
    }

    @Test func xmlParserDoesNotExpandExternalEntities() {
        let xxeXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <!DOCTYPE foo [
            <!ENTITY xxe SYSTEM "file:///etc/passwd">
        ]>
        <D:propertyupdate xmlns:D="DAV:" xmlns:C="http://example.com/ns">
            <D:set>
                <D:prop>
                    <C:secret>&xxe;</C:secret>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """
        let instructions = ProppatchRequestParser.parse(Data(xxeXML.utf8)) ?? []
        for inst in instructions {
            if case .set(_, let value) = inst {
                #expect(!value.contains("root:"))
            }
        }
    }

    // MARK: - Lock Manager Clock, Path Binding, and Case Insensitivity

    @Test func lockManagerDeterministicExpirationAndPathBinding() async throws {
        final class FakeClock: @unchecked Sendable {
            var now: Date
            init(_ date: Date) { self.now = date }
        }

        let clock = FakeClock(Date(timeIntervalSince1970: 1_000_000))
        let manager = WebDAVLockManager(now: { clock.now })

        let lock = try await manager.createLock(
            path: "/Vol/File.txt",
            owner: "alice",
            depth: .zero,
            scope: .exclusive,
            timeout: 60
        )

        // Case-insensitive match blocks access
        let checkCase = await manager.checkLockAccess(path: "/vol/file.txt", submittedTokens: [])
        if case .locked = checkCase {
            #expect(true)
        } else {
            Issue.record("Expected case-insensitive lock enforcement")
        }

        // Wrong path cannot unlock or refresh this token
        await #expect(throws: WebDAVLockManager.LockError.pathMismatch) {
            try await manager.unlock(token: lock.token, path: "/Vol/Other.txt")
        }
        await #expect(throws: WebDAVLockManager.LockError.pathMismatch) {
            _ = try await manager.refreshLock(token: lock.token, path: "/Vol/Other.txt", timeout: 60)
        }

        // Advance clock past expiration — lock expires deterministically without sleep()
        clock.now = clock.now.addingTimeInterval(61)
        let afterExpire = await manager.checkLockAccess(path: "/Vol/File.txt", submittedTokens: [])
        if case .unlocked = afterExpire {
            #expect(true)
        } else {
            Issue.record("Expected lock to expire after 61s")
        }
    }

    // MARK: - NIO Channel Handler Framing (413, 204, Expect: 100-continue)

    @Test func nioHandlerRejectsOversizedBodyWith413() async throws {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)
        let channelHandler = WebDAVChannelHandler(handler: handler, maxRequestBodySize: 16)
        let channel = EmbeddedChannel(handler: channelHandler)
        defer { _ = try? channel.finish() }

        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "100")
        let head = HTTPRequestHead(version: .http1_1, method: .PUT, uri: "/big.bin", headers: headers)

        try channel.writeInbound(HTTPServerRequestPart.head(head))
        try channel.writeInbound(HTTPServerRequestPart.end(nil))
        channel.embeddedEventLoop.run()

        let outboundHead = try channel.readOutbound(as: HTTPServerResponsePart.self)
        if case .head(let responseHead) = outboundHead {
            #expect(responseHead.status == .payloadTooLarge)
        } else {
            Issue.record("Expected 413 Payload Too Large response head")
        }
    }

    @Test func nioHandlerEmits100ContinueWhenRequested() async throws {
        let backend = TrackingWebDAVBackend()
        let handler = WebDAVHandler(backend: backend)
        let channelHandler = WebDAVChannelHandler(handler: handler, maxRequestBodySize: 1024)
        let channel = EmbeddedChannel(handler: channelHandler)
        defer { _ = try? channel.finish() }

        var headers = HTTPHeaders()
        headers.add(name: "Expect", value: "100-continue")
        headers.add(name: "Content-Length", value: "5")
        let head = HTTPRequestHead(version: .http1_1, method: .PUT, uri: "/small.bin", headers: headers)

        try channel.writeInbound(HTTPServerRequestPart.head(head))
        channel.embeddedEventLoop.run()

        let firstPart = try channel.readOutbound(as: HTTPServerResponsePart.self)
        if case .head(let interimHead) = firstPart {
            #expect(interimHead.status == .continue)
        } else {
            Issue.record("Expected 100 Continue interim response")
        }
    }

    // MARK: - AFPWebDAVBackend Regressions (Case-Only Rename, Truncation, Recursive Delete)

    private func makeAFPBackend() async -> (AFPWebDAVBackend, MockAFPTransport) {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(
                serverName: "TestServer",
                machineType: "Macintosh",
                versions: ["AFP2.1", "AFP2.2"],
                uams: ["No User Authent", "Cleartxt Passwrd"]
            )
        )
        await transport.setCommandResponse(18, result: .success(Data()))
        let client = AFPClient(transport: transport)
        let backend = AFPWebDAVBackend(client: client, readOnly: false)
        return (backend, transport)
    }

    @Test func afpBackendCaseOnlyRenameDoesNotDeleteTarget() async throws {
        let (backend, transport) = await makeAFPBackend()
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))
        // FPRename (command 28)
        await transport.setCommandResponse(28, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        _ = try await backend.move(from: "/TestVol/file.txt", to: "/TestVol/FILE.txt", overwrite: true)

        // MUST call FPRename (28) and MUST NOT call FPDelete (8) which would self-delete on case-insensitive HFS!
        #expect(await transport.wasCommandSent(28))
        #expect(await transport.wasCommandSent(8) == false)
    }

    @Test func afpBackendWriteFileCallsSetForkParamsToTruncate() async throws {
        let (backend, transport) = await makeAFPBackend()
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))
        // Existing file (100 bytes)
        await transport.setCommandResponse(34, result: .success(
            MockAFPTransport.makeFileDirParamsResponse(name: "doc.txt", isDirectory: false, nodeID: 50, dataForkLength: 100)
        ))
        await transport.setCommandResponse(26, result: .success(MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)))
        // FPSetForkParms (command 31)
        await transport.setCommandResponse(31, result: .success(Data()))
        var writeResp = Data()
        writeResp.append(contentsOf: withUnsafeBytes(of: Int32(3).bigEndian) { Array($0) })
        await transport.setWriteResponse(33, result: .success(writeResp))
        await transport.setCommandResponse(11, result: .success(Data()))
        await transport.setCommandResponse(4, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.writeFile(path: "/TestVol/doc.txt", data: Data("abc".utf8))
        #expect(created == false)
        // Must have called FPSetForkParms (31) to truncate leftover bytes from 100 -> 3!
        #expect(await transport.wasCommandSent(31))
    }

    @Test func afpBackendDeleteNonEmptyDirectoryRecurses() async throws {
        let (backend, transport) = await makeAFPBackend()
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))
        // Dir params for "folder"
        await transport.setCommandResponse(34, result: .success(
            MockAFPTransport.makeFileDirParamsResponse(name: "folder", isDirectory: true, nodeID: 77)
        ))
        // FPEnumerate returns one child file "inside.txt" on page 1, then -5018 (end of directory)
        let enumData = MockAFPTransport.makeEnumerateResponse(items: [
            MockAFPTransport.FileItem(name: "inside.txt", isDirectory: false, nodeID: 78, dataForkLength: 10)
        ])
        let enumCounter = CallCounter()
        await transport.setDynamicCommandHandler(9) { _ in
            enumCounter.increment()
            if enumCounter.count == 1 {
                return .success(enumData)
            }
            return .failure(AFPError.afpError(code: -5018))
        }

        // First FPDelete fails with kFPDirNotEmpty (-5007), subsequent deletes succeed
        let deleteCounter = CallCounter()
        await transport.setDynamicCommandHandler(8) { _ in
            deleteCounter.increment()
            if deleteCounter.count == 1 {
                return .failure(AFPError.afpError(code: -5007))
            }
            return .success(Data())
        }

        try await backend.connect(username: nil, password: nil)

        try await backend.delete(path: "/TestVol/folder")
        // 1st attempt (-5007) + child delete + final folder delete = 3 FPDelete calls
        #expect(deleteCounter.count == 3)
        #expect(await transport.wasCommandSent(9))
    }
}
