# SMB3 Server Implementation Plan (Pure Swift)

## Overview

This document outlines the plan for implementing an SMB2/3 server in pure Swift for ClassicShare. The server will expose Classic Mac AFP file servers to macOS Finder via SMB3.

**Goal**: Replace the WebDAV gateway with SMB3 for better Finder integration (native file system operations, proper metadata handling, resource fork support via named streams).

**Architecture**:
```
macOS Finder → SMB3 → SMBServer (Pure Swift) → AFP/ATP → Classic Mac
```

## Reference Documentation

- **MS-SMB2 Specification**: `Documentation/[MS-SMB2]-250728.txt` (497 pages)
- **libsmb2/AMSMB2**: `Dependencies/libsmb2/`, `Dependencies/AMSMB2/` (reference implementation)
- **Existing WebDAV Implementation**: `Sources/WebDAVServer/` (pattern reference)

## Phase 1: Protocol Foundation

### 1.1 SMB2 Message Types (`Sources/SMBServer/Protocol/`)

Create the core protocol message structures based on MS-SMB2 specification.

#### SMB2Header.swift
```swift
/// SMB2 Packet Header (64 bytes) - Section 2.2.1
struct SMB2Header {
    static let protocolId: UInt32 = 0x424D53FE  // 0xFE 'S' 'M' 'B'
    static let structureSize: UInt16 = 64

    var creditCharge: UInt16
    var status: UInt32  // NT status code (response) or ChannelSequence (request in 3.x)
    var command: SMB2Command
    var credits: UInt16  // CreditRequest (request) or CreditResponse (response)
    var flags: SMB2Flags
    var nextCommand: UInt32  // Offset to next command in compound request
    var messageId: UInt64
    var reserved: UInt32  // or AsyncId high bits
    var treeId: UInt32
    var sessionId: UInt64
    var signature: (UInt64, UInt64)  // 16 bytes
}

/// SMB2 Command codes - Section 2.2.1
enum SMB2Command: UInt16 {
    case negotiate = 0x0000
    case sessionSetup = 0x0001
    case logoff = 0x0002
    case treeConnect = 0x0003
    case treeDisconnect = 0x0004
    case create = 0x0005
    case close = 0x0006
    case flush = 0x0007
    case read = 0x0008
    case write = 0x0009
    case lock = 0x000A
    case ioctl = 0x000B
    case cancel = 0x000C
    case echo = 0x000D
    case queryDirectory = 0x000E
    case changeNotify = 0x000F
    case queryInfo = 0x0010
    case setInfo = 0x0011
    case oplockBreak = 0x0012
}

/// SMB2 Flags - Section 2.2.1
struct SMB2Flags: OptionSet {
    let rawValue: UInt32
    static let serverToRedir = SMB2Flags(rawValue: 0x00000001)  // Response flag
    static let asyncCommand = SMB2Flags(rawValue: 0x00000002)
    static let relatedOperations = SMB2Flags(rawValue: 0x00000004)
    static let signed = SMB2Flags(rawValue: 0x00000008)
    static let dfsOperations = SMB2Flags(rawValue: 0x10000000)
    static let replayOperation = SMB2Flags(rawValue: 0x20000000)
}
```

#### SMB2Negotiate.swift
```swift
/// NEGOTIATE Request - Section 2.2.3
struct SMB2NegotiateRequest {
    static let structureSize: UInt16 = 36
    var dialectCount: UInt16
    var securityMode: SMB2SecurityMode
    var reserved: UInt16 = 0
    var capabilities: SMB2Capabilities
    var clientGuid: UUID
    var negotiateContextOffset: UInt32  // SMB 3.1.1 only
    var negotiateContextCount: UInt16   // SMB 3.1.1 only
    var reserved2: UInt16 = 0
    var dialects: [SMB2Dialect]
    var negotiateContexts: [SMB2NegotiateContext]  // SMB 3.1.1 only
}

/// NEGOTIATE Response - Section 2.2.4
struct SMB2NegotiateResponse {
    static let structureSize: UInt16 = 65
    var securityMode: SMB2SecurityMode
    var dialectRevision: SMB2Dialect
    var negotiateContextCount: UInt16  // SMB 3.1.1 only
    var serverGuid: UUID
    var capabilities: SMB2Capabilities
    var maxTransactSize: UInt32
    var maxReadSize: UInt32
    var maxWriteSize: UInt32
    var systemTime: UInt64  // FILETIME
    var serverStartTime: UInt64  // FILETIME
    var securityBufferOffset: UInt16
    var securityBufferLength: UInt16
    var negotiateContextOffset: UInt32  // SMB 3.1.1 only
    var securityBuffer: Data  // SPNEGO token
    var negotiateContexts: [SMB2NegotiateContext]  // SMB 3.1.1 only
}

/// SMB2 Dialect versions - Section 2.2.3
enum SMB2Dialect: UInt16 {
    case smb202 = 0x0202  // SMB 2.0.2
    case smb210 = 0x0210  // SMB 2.1
    case smb300 = 0x0300  // SMB 3.0
    case smb302 = 0x0302  // SMB 3.0.2
    case smb311 = 0x0311  // SMB 3.1.1
    case wildcard = 0x02FF  // SMB 2.??? (wildcard)
}
```

### 1.2 Message Serialization (`Sources/SMBServer/Protocol/Serialization/`)

#### SMB2Encoder.swift
```swift
/// Encodes SMB2 messages to wire format
final class SMB2Encoder {
    private var buffer: Data

    func encodeHeader(_ header: SMB2Header)
    func encodeNegotiateResponse(_ response: SMB2NegotiateResponse)
    func encodeSessionSetupResponse(_ response: SMB2SessionSetupResponse)
    func encodeTreeConnectResponse(_ response: SMB2TreeConnectResponse)
    func encodeCreateResponse(_ response: SMB2CreateResponse)
    func encodeReadResponse(_ response: SMB2ReadResponse, data: Data)
    func encodeWriteResponse(_ response: SMB2WriteResponse)
    func encodeQueryDirectoryResponse(_ response: SMB2QueryDirectoryResponse, entries: [FileInfo])
    func encodeQueryInfoResponse(_ response: SMB2QueryInfoResponse, info: Data)
    func encodeErrorResponse(status: NTStatus)

    func finish() -> Data
}
```

#### SMB2Decoder.swift
```swift
/// Decodes SMB2 messages from wire format
final class SMB2Decoder {
    private var buffer: Data
    private var offset: Int

    func decodeHeader() throws -> SMB2Header
    func decodeNegotiateRequest() throws -> SMB2NegotiateRequest
    func decodeSessionSetupRequest() throws -> SMB2SessionSetupRequest
    func decodeTreeConnectRequest() throws -> SMB2TreeConnectRequest
    func decodeCreateRequest() throws -> SMB2CreateRequest
    func decodeReadRequest() throws -> SMB2ReadRequest
    func decodeWriteRequest() throws -> SMB2WriteRequest
    func decodeQueryDirectoryRequest() throws -> SMB2QueryDirectoryRequest
    func decodeQueryInfoRequest() throws -> SMB2QueryInfoRequest
    func decodeSetInfoRequest() throws -> SMB2SetInfoRequest
    func decodeCloseRequest() throws -> SMB2CloseRequest
}
```

### 1.3 NT Status Codes (`Sources/SMBServer/Protocol/NTStatus.swift`)

```swift
/// NT Status codes - [MS-ERREF] Section 2.3
enum NTStatus: UInt32 {
    case success = 0x00000000
    case pending = 0x00000103
    case moreBytesAvailable = 0x80000005
    case bufferOverflow = 0x80000005
    case noMoreFiles = 0x80000006

    // Error codes
    case invalidParameter = 0xC000000D
    case noSuchFile = 0xC000000F
    case accessDenied = 0xC0000022
    case objectNameNotFound = 0xC0000034
    case objectNameCollision = 0xC0000035
    case objectPathNotFound = 0xC000003A
    case sharingViolation = 0xC0000043
    case fileIsADirectory = 0xC00000BA
    case notADirectory = 0xC0000103
    case directoryNotEmpty = 0xC0000101
    case endOfFile = 0xC0000011
    case badNetworkName = 0xC00000CC
    case userSessionDeleted = 0xC0000203
    case networkSessionExpired = 0xC000035C
    case notSupported = 0xC00000BB
    case invalidDeviceRequest = 0xC0000010

    // Authentication
    case logonFailure = 0xC000006D
    case accountDisabled = 0xC0000072
    case passwordExpired = 0xC0000071
    case moreProcessingRequired = 0xC0000016
}
```

## Phase 2: Authentication Layer

### 2.1 SPNEGO/GSS-API Framework (`Sources/SMBServer/Auth/`)

SMB2 uses SPNEGO to negotiate authentication mechanisms. For our use case, we'll implement:
1. **NTLM** - Simple, no external infrastructure needed
2. **Anonymous/Guest** - For guest access

#### SPNEGO.swift
```swift
/// SPNEGO token handling (simplified for NTLM)
/// See [MS-SPNG] for full specification
struct SPNEGOToken {
    enum MechType {
        case ntlmssp  // 1.3.6.1.4.1.311.2.2.10
        case kerberos // 1.2.840.113554.1.2.2
    }

    static func parseNegTokenInit(_ data: Data) throws -> (mechTypes: [MechType], mechToken: Data?)
    static func createNegTokenResp(supportedMech: MechType?, responseToken: Data?, status: NegState) -> Data

    enum NegState: UInt8 {
        case acceptCompleted = 0
        case acceptIncomplete = 1
        case reject = 2
        case requestMic = 3
    }
}
```

### 2.2 NTLM Authentication (`Sources/SMBServer/Auth/NTLM.swift`)

```swift
/// NTLM authentication handler
/// See [MS-NLMP] for full specification
final class NTLMAuthenticator: Sendable {
    private let serverName: String
    private let domainName: String

    /// Process NTLM NEGOTIATE_MESSAGE, return CHALLENGE_MESSAGE
    func processNegotiate(_ message: Data) throws -> Data

    /// Process NTLM AUTHENTICATE_MESSAGE, verify credentials
    func processAuthenticate(_ message: Data,
                            credentialValidator: (String, String) async throws -> Bool) async throws -> AuthResult

    struct AuthResult {
        let authenticated: Bool
        let username: String
        let domain: String
        let sessionKey: Data?  // For signing/encryption
    }
}

/// NTLM message types
enum NTLMMessageType: UInt32 {
    case negotiate = 1
    case challenge = 2
    case authenticate = 3
}

/// NTLM flags
struct NTLMFlags: OptionSet {
    let rawValue: UInt32
    static let negotiateUnicode = NTLMFlags(rawValue: 0x00000001)
    static let negotiateOEM = NTLMFlags(rawValue: 0x00000002)
    static let requestTarget = NTLMFlags(rawValue: 0x00000004)
    static let negotiateNTLM = NTLMFlags(rawValue: 0x00000200)
    static let negotiateAlwaysSign = NTLMFlags(rawValue: 0x00008000)
    static let negotiateExtendedSessionSecurity = NTLMFlags(rawValue: 0x00080000)
    static let negotiateTargetInfo = NTLMFlags(rawValue: 0x00800000)
    static let negotiateVersion = NTLMFlags(rawValue: 0x02000000)
    static let negotiate128 = NTLMFlags(rawValue: 0x20000000)
    static let negotiateKeyExchange = NTLMFlags(rawValue: 0x40000000)
    static let negotiate56 = NTLMFlags(rawValue: 0x80000000)
}
```

### 2.3 Crypto Support (`Sources/SMBServer/Auth/NTLMCrypto.swift`)

```swift
import Crypto

/// NTLM cryptographic operations
enum NTLMCrypto {
    /// Compute NTLMv2 response
    /// NTHash = MD4(UTF16-LE(password))
    /// NTLMv2Hash = HMAC-MD5(NTHash, UPPER(username) + domain)
    /// NTLMv2Response = HMAC-MD5(NTLMv2Hash, serverChallenge + clientBlob)
    static func computeNTLMv2Response(
        password: String,
        username: String,
        domain: String,
        serverChallenge: Data,
        clientBlob: Data
    ) -> Data

    /// MD4 hash (needed for NT hash)
    static func md4(_ data: Data) -> Data

    /// Generate 8-byte server challenge
    static func generateChallenge() -> Data
}
```

## Phase 3: Session Management

### 3.1 Connection State (`Sources/SMBServer/Session/`)

#### SMBConnection.swift
```swift
/// Represents an SMB client connection
actor SMBConnection {
    let id: UUID
    let remoteAddress: String

    // Negotiation state
    private(set) var negotiatedDialect: SMB2Dialect?
    private(set) var serverGuid: UUID
    private(set) var maxTransactSize: UInt32 = 1024 * 1024
    private(set) var maxReadSize: UInt32 = 64 * 1024
    private(set) var maxWriteSize: UInt32 = 64 * 1024

    // Sessions (SessionId -> Session)
    private var sessions: [UInt64: SMBSession] = [:]

    // Message processing
    private var nextMessageId: UInt64 = 0
    private var creditBalance: UInt16 = 1

    func createSession() -> SMBSession
    func getSession(_ sessionId: UInt64) -> SMBSession?
    func removeSession(_ sessionId: UInt64)

    func allocateCredits(_ requested: UInt16) -> UInt16
    func consumeCredits(_ count: UInt16) throws
}
```

#### SMBSession.swift
```swift
/// Represents an authenticated SMB session
actor SMBSession {
    let sessionId: UInt64
    let username: String

    // Authentication state
    private(set) var state: AuthState = .inProgress
    private(set) var sessionKey: Data?

    // Tree connections (TreeId -> TreeConnection)
    private var trees: [UInt32: TreeConnection] = [:]

    enum AuthState {
        case inProgress
        case authenticated
        case expired
    }

    func connectTree(shareName: String, backend: SMBBackend) async throws -> TreeConnection
    func getTree(_ treeId: UInt32) -> TreeConnection?
    func disconnectTree(_ treeId: UInt32) async throws
}
```

#### TreeConnection.swift
```swift
/// Represents a tree connection to a share
actor TreeConnection {
    let treeId: UInt32
    let shareName: String
    let shareType: SMBShareType

    // Open handles (FileId -> OpenHandle)
    private var handles: [SMB2FileId: OpenHandle] = [:]
    private var nextHandleId: UInt64 = 1

    func createHandle(path: String, accessMask: SMBAccessMask,
                     disposition: SMBCreateDisposition) async throws -> OpenHandle
    func getHandle(_ fileId: SMB2FileId) -> OpenHandle?
    func closeHandle(_ fileId: SMB2FileId) async throws
}
```

### 3.2 File Handle Management

#### OpenHandle.swift
```swift
/// Represents an open file or directory handle
struct OpenHandle: Sendable {
    let fileId: SMB2FileId
    let path: String
    let isDirectory: Bool
    let accessMask: SMBAccessMask
    let createOptions: SMBCreateOptions

    // Backend-specific handle
    let backendHandle: SMBFileHandle

    // Directory enumeration state (for QUERY_DIRECTORY)
    var enumerationState: DirectoryEnumerationState?
}

/// SMB2 File ID (16 bytes)
struct SMB2FileId: Hashable, Sendable {
    let persistent: UInt64  // Durable handle ID
    let volatile: UInt64    // Session-specific handle ID
}
```

## Phase 4: Command Handlers

### 4.1 Command Dispatcher (`Sources/SMBServer/Handlers/`)

#### CommandDispatcher.swift
```swift
/// Routes SMB2 commands to appropriate handlers
actor CommandDispatcher {
    private let backend: SMBBackend

    func dispatch(
        connection: SMBConnection,
        header: SMB2Header,
        payload: Data
    ) async throws -> Data {
        switch header.command {
        case .negotiate:
            return try await handleNegotiate(connection, payload)
        case .sessionSetup:
            return try await handleSessionSetup(connection, header, payload)
        case .logoff:
            return try await handleLogoff(connection, header, payload)
        case .treeConnect:
            return try await handleTreeConnect(connection, header, payload)
        case .treeDisconnect:
            return try await handleTreeDisconnect(connection, header, payload)
        case .create:
            return try await handleCreate(connection, header, payload)
        case .close:
            return try await handleClose(connection, header, payload)
        case .read:
            return try await handleRead(connection, header, payload)
        case .write:
            return try await handleWrite(connection, header, payload)
        case .queryDirectory:
            return try await handleQueryDirectory(connection, header, payload)
        case .queryInfo:
            return try await handleQueryInfo(connection, header, payload)
        case .setInfo:
            return try await handleSetInfo(connection, header, payload)
        case .flush:
            return try await handleFlush(connection, header, payload)
        case .echo:
            return try await handleEcho(connection, header, payload)
        case .ioctl:
            return try await handleIoctl(connection, header, payload)
        case .cancel:
            return try await handleCancel(connection, header, payload)
        default:
            throw SMBError.unsupportedCommand(header.command)
        }
    }
}
```

### 4.2 Core Command Handlers

Each handler follows this pattern:
1. Decode request
2. Validate session/tree/handle
3. Perform operation via backend
4. Encode response

#### NegotiateHandler.swift
```swift
func handleNegotiate(_ connection: SMBConnection, _ payload: Data) async throws -> Data {
    let decoder = SMB2Decoder(payload)
    let request = try decoder.decodeNegotiateRequest()

    // Select highest common dialect
    let dialect = selectDialect(request.dialects)

    // Store negotiation state
    await connection.setNegotiatedDialect(dialect)

    // Build SPNEGO token for authentication
    let spnegoToken = SPNEGOToken.createNegTokenInit(mechanisms: [.ntlmssp])

    // Build response
    let response = SMB2NegotiateResponse(
        securityMode: .signingEnabled,
        dialectRevision: dialect,
        serverGuid: connection.serverGuid,
        capabilities: [.largeMTU, .leasing],
        maxTransactSize: connection.maxTransactSize,
        maxReadSize: connection.maxReadSize,
        maxWriteSize: connection.maxWriteSize,
        systemTime: currentFileTime(),
        serverStartTime: serverStartFileTime,
        securityBuffer: spnegoToken
    )

    return SMB2Encoder.encode(response)
}
```

#### SessionSetupHandler.swift
```swift
func handleSessionSetup(_ connection: SMBConnection, _ header: SMB2Header, _ payload: Data) async throws -> Data {
    let decoder = SMB2Decoder(payload)
    let request = try decoder.decodeSessionSetupRequest()

    // Get or create session
    let session = header.sessionId == 0
        ? await connection.createSession()
        : await connection.getSession(header.sessionId)

    // Process SPNEGO/NTLM token
    let spnegoResult = try SPNEGOToken.parseNegTokenResp(request.securityBuffer)

    switch spnegoResult {
    case .ntlmNegotiate(let ntlmMessage):
        // Send NTLM challenge
        let challenge = try ntlmAuthenticator.processNegotiate(ntlmMessage)
        let responseToken = SPNEGOToken.createNegTokenResp(
            status: .acceptIncomplete,
            responseToken: challenge
        )
        return encodeSessionSetupResponse(status: .moreProcessingRequired, token: responseToken)

    case .ntlmAuthenticate(let ntlmMessage):
        // Verify credentials
        let result = try await ntlmAuthenticator.processAuthenticate(ntlmMessage) { username, domain in
            // Validate against backend
            await backend.authenticate(username: username, password: "")
        }

        if result.authenticated {
            await session.setAuthenticated(username: result.username, sessionKey: result.sessionKey)
            let responseToken = SPNEGOToken.createNegTokenResp(status: .acceptCompleted)
            return encodeSessionSetupResponse(status: .success, token: responseToken)
        } else {
            throw SMBError.authenticationFailed
        }
    }
}
```

#### CreateHandler.swift
```swift
func handleCreate(_ connection: SMBConnection, _ header: SMB2Header, _ payload: Data) async throws -> Data {
    let session = try await getSession(connection, header)
    let tree = try await getTree(session, header)

    let decoder = SMB2Decoder(payload)
    let request = try decoder.decodeCreateRequest()

    // Handle named streams (e.g., "file.txt:AFP_Resource:$DATA")
    let (basePath, streamName) = parseStreamPath(request.name)

    // Create/open via backend
    let result = try await backend.create(
        treeID: tree.treeId,
        path: basePath,
        accessMask: request.desiredAccess,
        attributes: request.fileAttributes,
        shareAccess: request.shareAccess,
        disposition: request.createDisposition,
        options: request.createOptions
    )

    // Register handle
    let handle = await tree.createHandle(
        path: basePath,
        streamName: streamName,
        accessMask: request.desiredAccess,
        backendHandle: result.handle
    )

    return encodeCreateResponse(result, fileId: handle.fileId)
}
```

#### ReadHandler.swift / WriteHandler.swift
```swift
func handleRead(_ connection: SMBConnection, _ header: SMB2Header, _ payload: Data) async throws -> Data {
    let session = try await getSession(connection, header)
    let tree = try await getTree(session, header)

    let decoder = SMB2Decoder(payload)
    let request = try decoder.decodeReadRequest()

    let handle = try await getHandle(tree, request.fileId)

    // Read via backend (or stream if applicable)
    let data: Data
    if let streamName = handle.streamName {
        data = try await backend.readStream(
            handle: handle.backendHandle,
            streamName: streamName,
            offset: request.offset,
            length: request.length
        ) ?? Data()
    } else {
        data = try await backend.read(
            handle: handle.backendHandle,
            offset: request.offset,
            length: request.length
        )
    }

    return encodeReadResponse(data)
}
```

#### QueryDirectoryHandler.swift
```swift
func handleQueryDirectory(_ connection: SMBConnection, _ header: SMB2Header, _ payload: Data) async throws -> Data {
    let session = try await getSession(connection, header)
    let tree = try await getTree(session, header)

    let decoder = SMB2Decoder(payload)
    let request = try decoder.decodeQueryDirectoryRequest()

    let handle = try await getHandle(tree, request.fileId)

    // Query directory via backend
    let entries = try await backend.queryDirectory(
        handle: handle.backendHandle,
        pattern: request.fileName,
        infoClass: request.fileInformationClass,
        flags: request.flags
    )

    if entries.isEmpty {
        throw SMBError.ntStatus(.noMoreFiles)
    }

    // Encode directory entries based on information class
    return encodeQueryDirectoryResponse(entries, infoClass: request.fileInformationClass)
}
```

## Phase 5: Network Layer

### 5.1 TCP Server (`Sources/SMBServer/Network/`)

#### SMBTCPServer.swift
```swift
import NIOCore
import NIOPosix

/// SMB server listening on TCP port 445
public actor SMBServer {
    private let host: String
    private let port: Int
    private let backend: SMBBackend

    private var channel: Channel?
    private let group: EventLoopGroup

    public init(host: String = "0.0.0.0", port: Int = 445, backend: SMBBackend) {
        self.host = host
        self.port = port
        self.backend = backend
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    }

    public func start() async throws {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandlers([
                    SMBFrameDecoder(),
                    SMBFrameEncoder(),
                    SMBConnectionHandler(backend: self.backend)
                ])
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        channel = try await bootstrap.bind(host: host, port: port).get()
        logger.info("SMB server listening on \(host):\(port)")
    }

    public func stop() async {
        try? await channel?.close()
        try? await group.shutdownGracefully()
    }
}
```

### 5.2 Message Framing

SMB over TCP uses a 4-byte length prefix (NetBIOS session service framing):

#### SMBFrameDecoder.swift
```swift
final class SMBFrameDecoder: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer

    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        // Need at least 4 bytes for length prefix
        guard buffer.readableBytes >= 4 else {
            return .needMoreData
        }

        // Read NetBIOS session service header (4 bytes)
        // Byte 0: Message type (0x00 for session message)
        // Bytes 1-3: Length (24-bit big-endian)
        let savedReaderIndex = buffer.readerIndex

        guard let typeAndLength = buffer.readInteger(as: UInt32.self) else {
            return .needMoreData
        }

        let messageType = UInt8(typeAndLength >> 24)
        let length = Int(typeAndLength & 0x00FFFFFF)

        guard messageType == 0x00 else {
            throw SMBError.invalidFrame
        }

        guard buffer.readableBytes >= length else {
            buffer.moveReaderIndex(to: savedReaderIndex)
            return .needMoreData
        }

        guard var slice = buffer.readSlice(length: length) else {
            return .needMoreData
        }

        context.fireChannelRead(wrapInboundOut(slice))
        return .continue
    }
}
```

#### SMBFrameEncoder.swift
```swift
final class SMBFrameEncoder: MessageToByteEncoder {
    typealias OutboundIn = ByteBuffer

    func encode(data: ByteBuffer, out: inout ByteBuffer) throws {
        // Write NetBIOS session service header
        let length = data.readableBytes
        let header = UInt32(length)  // Type 0x00 + 24-bit length
        out.writeInteger(header)
        out.writeImmutableBuffer(data)
    }
}
```

### 5.3 Connection Handler

#### SMBConnectionHandler.swift
```swift
final class SMBConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let backend: SMBBackend
    private let connection: SMBConnection
    private let dispatcher: CommandDispatcher

    init(backend: SMBBackend) {
        self.backend = backend
        self.connection = SMBConnection()
        self.dispatcher = CommandDispatcher(backend: backend)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)

        Task {
            do {
                // Decode header
                let headerData = buffer.readData(length: 64)!
                let header = try SMB2Decoder(headerData).decodeHeader()

                // Get payload
                let payload = buffer.readData(length: buffer.readableBytes) ?? Data()

                // Dispatch command
                let response = try await dispatcher.dispatch(
                    connection: connection,
                    header: header,
                    payload: payload
                )

                // Send response
                var responseBuffer = context.channel.allocator.buffer(capacity: response.count)
                responseBuffer.writeBytes(response)
                context.writeAndFlush(wrapOutboundOut(responseBuffer), promise: nil)

            } catch let error as SMBError {
                // Send error response
                sendErrorResponse(context: context, status: error.ntStatus)
            } catch {
                sendErrorResponse(context: context, status: .internalError)
            }
        }
    }
}
```

## Phase 6: AFP Backend Integration

### 6.1 Update AFPSMBBackend

The existing `AFPSMBBackend.swift` is mostly usable but needs updates:

1. **Named Streams for Resource Forks**: Map `filename:AFP_Resource:$DATA` to AFP resource fork operations
2. **FinderInfo Stream**: Map `filename:AFP_AfpInfo:$DATA` to AFP FinderInfo
3. **Time Conversion**: Convert between AFP Mac epoch and SMB FILETIME

#### Updated AFPSMBBackend.swift
```swift
// Add resource fork support via named streams
func readStream(handle: SMBFileHandle, streamName: String, offset: UInt64, length: UInt32) async throws -> Data? {
    switch streamName.lowercased() {
    case "afp_resource", ":afp_resource:$data":
        // Read resource fork
        guard let forkRef = handle.afpResourceForkRef else {
            // Open resource fork if not already open
            let resourceFork = try await afpClient.openFork(
                volumeID: handle.volumeID,
                directoryID: handle.afpDirectoryID ?? 2,
                path: handle.path,
                resourceFork: true,
                accessMode: .read
            )
            return try await afpClient.read(forkRef: resourceFork, offset: offset, length: Int(length))
        }
        return try await afpClient.read(forkRef: forkRef, offset: offset, length: Int(length))

    case "afp_afpinfo", ":afp_afpinfo:$data":
        // Return AFP info (FinderInfo, etc.)
        let params = try await afpClient.getFileDirParms(
            volumeID: handle.volumeID,
            directoryID: handle.afpDirectoryID ?? 2,
            path: handle.path,
            fileBitmap: [.finderInfo],
            directoryBitmap: [.finderInfo]
        )
        return params.finderInfo

    default:
        return nil
    }
}

func listStreams(handle: SMBFileHandle) async throws -> [SMBStreamInfo] {
    var streams = [SMBStreamInfo]()

    // Main data stream
    let info = try await queryInfo(handle: handle, infoClass: .standardInformation)
    streams.append(SMBStreamInfo(name: "::$DATA", size: info.size))

    // Check for resource fork
    if let resourceForkSize = try? await getResourceForkSize(handle) {
        if resourceForkSize > 0 {
            streams.append(SMBStreamInfo(name: ":AFP_Resource:$DATA", size: resourceForkSize))
        }
    }

    // AFP info stream (always present for AFP files)
    streams.append(SMBStreamInfo(name: ":AFP_AfpInfo:$DATA", size: 60))

    return streams
}
```

## Phase 7: Implementation Order

### Week 1-2: Protocol Foundation
1. [ ] Create `Sources/SMBServer/Protocol/` directory structure
2. [ ] Implement SMB2Header and all message type structs
3. [ ] Implement SMB2Encoder with unit tests
4. [ ] Implement SMB2Decoder with unit tests
5. [ ] Implement NTStatus enum

### Week 3-4: Authentication
1. [ ] Implement basic SPNEGO parsing (just enough for NTLM)
2. [ ] Implement NTLMAuthenticator (NTLMv2)
3. [ ] Implement MD4 (required for NT hash)
4. [ ] Add unit tests for NTLM authentication

### Week 5-6: Session Management
1. [ ] Implement SMBConnection actor
2. [ ] Implement SMBSession actor
3. [ ] Implement TreeConnection actor
4. [ ] Implement OpenHandle management
5. [ ] Add credit management

### Week 7-8: Command Handlers
1. [ ] Implement NEGOTIATE handler
2. [ ] Implement SESSION_SETUP handler
3. [ ] Implement TREE_CONNECT/DISCONNECT handlers
4. [ ] Implement CREATE/CLOSE handlers
5. [ ] Implement READ/WRITE handlers
6. [ ] Implement QUERY_DIRECTORY handler
7. [ ] Implement QUERY_INFO/SET_INFO handlers
8. [ ] Implement ECHO handler

### Week 9-10: Network Layer
1. [ ] Implement SMBFrameDecoder/Encoder
2. [ ] Implement SMBConnectionHandler
3. [ ] Implement SMBServer (TCP listener)
4. [ ] Integration testing with smbclient

### Week 11-12: Integration & Testing
1. [ ] Update AFPSMBBackend for named streams
2. [ ] Test with macOS Finder
3. [ ] Fix compatibility issues
4. [ ] Performance optimization

## File Structure

```
Sources/SMBServer/
├── Protocol/
│   ├── SMB2Header.swift
│   ├── SMB2Commands.swift          # All command request/response structs
│   ├── SMB2Negotiate.swift
│   ├── SMB2Session.swift
│   ├── SMB2Tree.swift
│   ├── SMB2Create.swift
│   ├── SMB2ReadWrite.swift
│   ├── SMB2QueryDirectory.swift
│   ├── SMB2QueryInfo.swift
│   ├── NTStatus.swift
│   └── Serialization/
│       ├── SMB2Encoder.swift
│       └── SMB2Decoder.swift
├── Auth/
│   ├── SPNEGO.swift
│   ├── NTLM.swift
│   └── NTLMCrypto.swift
├── Session/
│   ├── SMBConnection.swift
│   ├── SMBSession.swift
│   ├── TreeConnection.swift
│   └── OpenHandle.swift
├── Handlers/
│   ├── CommandDispatcher.swift
│   ├── NegotiateHandler.swift
│   ├── SessionSetupHandler.swift
│   ├── TreeHandler.swift
│   ├── CreateHandler.swift
│   ├── ReadWriteHandler.swift
│   ├── QueryDirectoryHandler.swift
│   └── QueryInfoHandler.swift
├── Network/
│   ├── SMBTCPServer.swift
│   ├── SMBFrameDecoder.swift
│   ├── SMBFrameEncoder.swift
│   └── SMBConnectionHandler.swift
├── SMBTypes.swift                  # (existing - keep)
├── SMBErrors.swift                 # (update for pure Swift)
├── SMBBackend.swift               # (existing - keep)
└── AFPSMBBackend.swift            # (update for streams)
```

## Testing Strategy

### Unit Tests
- Protocol encoding/decoding with known-good packets captured from Windows/macOS
- NTLM authentication with test vectors from MS-NLMP
- Session state machine transitions

### Integration Tests
- Use `smbclient` (Linux) to test basic operations
- Capture packets with Wireshark for debugging

### Finder Compatibility Tests
- Connect from macOS Finder
- Browse directories
- Copy files (both directions)
- Copy files with resource forks
- Verify metadata preservation

## Dependencies

```swift
// Package.swift additions
.package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
.package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),

.target(
    name: "SMBServer",
    dependencies: [
        "AFPProtocol",
        "Utilities",
        "Shared",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
    ],
    path: "Sources/SMBServer"
),
```

## Notes

### Minimum Viable Product
For initial Finder compatibility, we need:
1. SMB 2.0.2 or 2.1 dialect (simpler, no encryption required)
2. NTLM authentication (no Kerberos)
3. Basic file operations (CREATE, READ, WRITE, CLOSE)
4. Directory listing (QUERY_DIRECTORY)
5. File info (QUERY_INFO, SET_INFO)

### Deferred Features
- SMB 3.x encryption/signing
- Kerberos authentication
- Oplocks/leases (can return success without implementing caching)
- Change notifications
- Durable handles

### Known Finder Quirks
- Finder sends CREATE with DELETE_ON_CLOSE for temporary files during copy
- Finder checks for AFP_AfpInfo stream to detect AFP-compatible servers
- Finder may send multiple QUERY_DIRECTORY calls with RESTART_SCANS flag
