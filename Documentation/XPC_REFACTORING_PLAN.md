# XPC Protocol Refactoring Plan

## Overview

Refactor the XPC layer from a high-level AFP transport abstraction to a low-level I/O abstraction. This moves protocol logic (DSI parsing, ATP, ASP, NBP) into client libraries, making the helper a simple I/O proxy.

### Current Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│ FSKit Extension / CLI                                           │
│ ┌─────────────────────────────────────────────────────────────┐ │
│ │ AFPClient (AFP commands)                                    │ │
│ └──────────────────────────┬──────────────────────────────────┘ │
│                            │ XPC: sendAFPCommand()              │
└────────────────────────────┼────────────────────────────────────┘
                             ▼
┌─────────────────────────────────────────────────────────────────┐
│ AfterTalkHelper                                                 │
│ ┌─────────────────────────────────────────────────────────────┐ │
│ │ DSI Session / ASP+ATP Session (protocol logic here)         │ │
│ └──────────────────────────┬──────────────────────────────────┘ │
│                            │ TCP / EtherTalk                    │
└────────────────────────────┼────────────────────────────────────┘
                             ▼
                        [ Network ]
```

**Problems:**
- Protocol logic duplicated (helper vs standalone CLI)
- High-level abstraction doesn't match transport semantics
- `discoverServers()` is inconsistent with `sendAFPCommand()`

### New Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│ FSKit Extension / CLI                                           │
│ ┌─────────────────────────────────────────────────────────────┐ │
│ │ AFPClient (AFP commands)                                    │ │
│ ├─────────────────────────────────────────────────────────────┤ │
│ │ DSI Session (framing, request IDs)   OR   ASP/ATP/NBP       │ │
│ └──────────────────────────┬──────────────────────────────────┘ │
│                            │ XPC: send()/recv()                    │
└────────────────────────────┼────────────────────────────────────┘
                             ▼
┌─────────────────────────────────────────────────────────────────┐
│ AfterTalkHelper (thin I/O layer)                                │
│ ┌───────────────────────┐ ┌───────────────────────────────────┐ │
│ │ DSI: TCP + framing    │ │ DDP: EtherTalk raw packets        │ │
│ └───────────────────────┘ └───────────────────────────────────┘ │
└─────────────────────────────────────────────────────────────────┘
                             ▼
                        [ Network ]
```

**Benefits:**
- Single protocol implementation used by all clients
- Helper is trivially simple (just I/O)
- Clean separation: DSI = request/response, DDP = packets

---

## New XPC Protocols

### AfterTalkDSIProtocol (I/O - TCP)

```swift
@objc public protocol AfterTalkDSIProtocol {
    func connect(host: String, port: UInt16, reply: @escaping (Error?) -> Void)
    func send(_ frame: Data, reply: @escaping (Error?) -> Void)
    func recv(reply: @escaping (Data?, Error?) -> Void)
    func disconnect(reply: @escaping (Error?) -> Void)
}
```

- **1 XPC connection = 1 DSI session = 1 TCP connection**
- Helper handles: TCP connect, DSI framing only (read 16-byte header + payload, deliver complete frame)
- Client handles: All DSI semantics (tickle, attention, request/response matching, request IDs)

### AfterTalkDDPProtocol

```swift
@objc public protocol AfterTalkDDPProtocol {
    func bind(interface: String, socket: UInt8, reply: @escaping (DDPBindResult?, Error?) -> Void)
    func send(dest: DDPAddress, ddpType: UInt8, data: Data, reply: @escaping (Error?) -> Void)
    func recv(reply: @escaping (DDPPacket?, Error?) -> Void)
    func unbind(reply: @escaping (Error?) -> Void)
}
```

- **1 XPC connection = 1 DDP socket**
- Helper handles: EtherTalk/BPF, AARP, raw packet I/O
- Client handles: ATP, ASP, NBP, AFP

### AfterTalkMonitorProtocol (GUI App)

```swift
@objc public protocol AfterTalkMonitorProtocol {
    /// Subscribe to log messages. Returns existing log history.
    func subscribeLogs(reply: @escaping ([XPCLogMessage]?, Error?) -> Void)
    func unsubscribeLogs(reply: @escaping (Error?) -> Void)

    /// Get active connection info for display
    func getConnections(reply: @escaping ([XPCConnectionInfo]?, Error?) -> Void)
}

@objc public protocol AfterTalkMonitorClientProtocol {
    /// Called when new log message arrives
    @objc optional func didReceiveLog(_ message: XPCLogMessage)

    /// Called when connection list changes
    @objc optional func didUpdateConnections(_ connections: [XPCConnectionInfo])
}
```

- Separate from I/O protocols
- GUI app subscribes to logs and connection updates
- Helper broadcasts to all subscribed monitor clients

### Async XPC Wrapper

Custom wrapper for async/await support (no third-party dependencies):

```swift
/// Wraps NSXPCConnection with async/await and proper error handling
public actor XPCConnection<Protocol> {
    private let connection: NSXPCConnection
    private var continuations: [UUID: CheckedContinuation<Any, Error>] = [:]

    public init(serviceName: String, interface: NSXPCInterface) {
        connection = NSXPCConnection(machServiceName: serviceName)
        connection.remoteObjectInterface = interface

        connection.invalidationHandler = { [weak self] in
            self?.failAllContinuations(XPCError.connectionInvalidated)
        }
        connection.interruptionHandler = { [weak self] in
            self?.failAllContinuations(XPCError.connectionInterrupted)
        }

        connection.resume()
    }

    /// Get proxy and call method with async/await
    public func call<T>(_ block: @escaping (Protocol, @escaping (T?, Error?) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                continuation.resume(throwing: error)
            } as! Protocol

            block(proxy) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let result {
                    continuation.resume(returning: result)
                } else {
                    continuation.resume(throwing: XPCError.unexpectedNil)
                }
            }
        }
    }

    /// Call method that returns only error (no result)
    public func callVoid(_ block: @escaping (Protocol, @escaping (Error?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                continuation.resume(throwing: error)
            } as! Protocol

            block(proxy) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}

public enum XPCError: Error {
    case connectionInvalidated
    case connectionInterrupted
    case unexpectedNil
}
```

Usage:

```swift
let conn = XPCConnection<AfterTalkDSIProtocol>(
    serviceName: "com.codebutler.aftertalk.helper",
    interface: AfterTalkXPC.dsiInterface()
)

// Connect
try await conn.callVoid { proxy, reply in
    proxy.connect(host: "192.168.1.50", port: 548, reply: reply)
}

// Send a frame
try await conn.callVoid { proxy, reply in
    proxy.send(frame, reply: reply)
}

// Receive next frame (blocks until available)
let response = try await conn.call { proxy, reply in
    proxy.recv(reply: reply)
}
```

---

## Refactoring Phases

### Phase 1: Define New Protocols

**Files to create:**
- `Libraries/Shared/XPC/AfterTalkDSIProtocol.swift`
- `Libraries/Shared/XPC/AfterTalkDDPProtocol.swift`
- `Libraries/Shared/XPC/DDPTypes.swift` (DDPAddress, DDPBindResult, DDPPacket)

**Files to deprecate (later):**
- `Libraries/Shared/XPC/AfterTalkHelperProtocol.swift`
- `Libraries/Shared/XPC/XPCNetworkTransport.swift`
- `Libraries/Shared/XPC/XPCServerInfo.swift`
- `Libraries/Shared/XPC/XPCConnectionInfo.swift`

### Phase 2: Implement Helper DSI Handler

**New file:** `Apps/AfterTalkHelper/DSIHandler.swift`

```swift
actor DSIHandler: AfterTalkDSIProtocol {
    private var connection: NIOAsyncChannel<ByteBuffer, ByteBuffer>?

    func connect(host: String, port: UInt16) async throws {
        // Open TCP connection
    }

    func send(_ frame: Data) async throws {
        // Write complete DSI frame to TCP socket
    }

    func recv() async throws -> Data {
        // Read 16-byte DSI header from TCP
        // Parse totalDataLength from header
        // Read payload bytes
        // Return complete frame (header + payload)
    }

    func disconnect() async throws {
        // Close TCP connection
    }
}
```

**Key point:** Helper does DSI *framing* only — it reads the header to know how many payload bytes to read, then delivers the complete frame. It does not inspect command types, respond to tickles, or match request IDs. Pure pipe.

### Phase 3: Implement Helper DDP Handler

**New file:** `Apps/AfterTalkHelper/DDPHandler.swift`

```swift
actor DDPHandler: AfterTalkDDPProtocol {
    private var transport: EtherTalkTransport?
    private var boundSocket: UInt8?
    private var localAddress: (net: UInt16, node: UInt8)?

    func bind(interface: String, socket: UInt8) async throws -> DDPBindResult {
        // Open BPF on interface
        // Run AARP to get our address
        // Allocate socket number
        // Return (network, node, socket)
    }

    func send(dest: DDPAddress, ddpType: UInt8, data: Data) async throws {
        // Build DDP packet
        // Send via EtherTalk
    }

    func recv() async throws -> DDPPacket {
        // Read next packet from BPF
        // Filter to our socket
        // Return (source address, ddpType, data)
    }

    func unbind() async throws {
        // Close BPF
    }
}
```

### Phase 4: Create Client-Side DSI Transport

**New file:** `Libraries/AFPProtocol/Transport/XPCDSITransport.swift`

```swift
public actor XPCDSITransport: DSITransport {
    private let connection: NSXPCConnection
    private var proxy: AfterTalkDSIProtocol

    public func connect(host: String, port: UInt16) async throws {
        try await withCheckedThrowingContinuation { cont in
            proxy.connect(host: host, port: port) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }
    }

    public func send(_ frame: Data) async throws {
        try await withCheckedThrowingContinuation { cont in
            proxy.send(frame) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }
    }

    public func recv() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            proxy.recv { data, error in
                if let error { cont.resume(throwing: error) }
                else if let data { cont.resume(returning: data) }
                else { cont.resume(throwing: XPCError.unexpectedNil) }
            }
        }
    }
}
```

This replaces the current `XPCTransport` which operates at AFP level.

### Phase 5: Create Client-Side DDP Transport

**New file:** `Libraries/AppleTalk/Transport/XPCDDPTransport.swift`

```swift
public actor XPCDDPTransport: DDPTransport {
    private let connection: NSXPCConnection
    private var proxy: AfterTalkDDPProtocol
    private var localAddress: DDPAddress?

    public func bind(interface: String, socket: UInt8) async throws -> DDPAddress {
        // Call bind, store local address
    }

    public func send(to dest: DDPAddress, type: UInt8, data: Data) async throws {
        // Call send
    }

    public func receive() async throws -> (source: DDPAddress, type: UInt8, data: Data) {
        // Call recv
    }
}
```

### Phase 6: Refactor ATP/ASP/NBP to use DDPTransport abstraction

ATP/ASP/NBP already live in `Libraries/AFPProtocol/AppleTalk/`. They currently depend on
`AppleTalkTransport` directly. Refactor them to use a `DDPTransport` protocol so the same
code works both standalone (direct BPF) and over XPC.

**Files to refactor:**

| File | Change |
|------|--------|
| `Libraries/AFPProtocol/AppleTalk/ATPClient.swift` | Use `DDPTransport` protocol |
| `Libraries/AFPProtocol/AppleTalk/ASPClient.swift` | Use `ATPClient` (unchanged) |
| `Libraries/AFPProtocol/AppleTalk/AppleTalkTransport.swift` | Implement `DDPTransport` for direct mode |
| `Libraries/AFPProtocol/AppleTalk/AppleTalkPacketDispatcher.swift` | Use `DDPTransport` for recv |

**New protocol stack in client:**

```
AFPClient
    │
    ├── DSI path: DSISession(transport: XPCDSITransport)
    │
    └── ASP path: ASPClient
                      │
                      └── ATPClient
                              │
                              ├── Direct: AppleTalkTransport (BPF)
                              └── XPC:    XPCDDPTransport
```

### Phase 7: Update ServiceFactory / TransportFactory

The `ServiceFactory` protocol already exists at `Libraries/AFPSession/ServiceFactory.swift`
with `RuntimeMode.standalone` and `RuntimeMode.xpc`. The XPC implementations need updating.

**Files to modify:**

| File | Change |
|------|--------|
| `Libraries/AFPSession/TransportFactory.swift` | Create DSI/DDP transports via XPC |
| `Apps/AfterTalkCLI/Services/XPCServiceFactory.swift` | Use new low-level XPC protocols |
| `Apps/AfterTalkCLI/Services/StandaloneServiceFactory.swift` | No changes needed |

### Phase 8: Update FSKit Extension

**File:** `Apps/AfterTalkFS/Extension/AFPFileSystem.swift`

Change from:
```swift
let transport = XPCTransport(...)  // Old: AFP-level XPC
let client = AFPClient(transport: transport)
```

To:
```swift
// TCP path
let dsiTransport = XPCDSITransport(...)
let dsiSession = DSISession(transport: dsiTransport)
let client = AFPClient(session: dsiSession)

// AppleTalk path
let ddpTransport = XPCDDPTransport(...)
let atpSession = ATPClient(transport: ddpTransport)
let aspSession = ASPClient(atp: atpSession)
let client = AFPClient(session: aspSession)
```

### Phase 9: Remove Old XPC Protocol

Once everything works:

1. Delete `Libraries/Shared/XPC/AfterTalkHelperProtocol.swift`
2. Delete `Libraries/AFPProtocol/XPCTransport.swift`
3. Delete old `ConnectionHandler` in helper (replaced by DSIHandler/DDPHandler)
4. Delete `Libraries/Shared/XPC/XPCNetworkTransport.swift`

---

## File Changes Summary

### New Files

```
Libraries/Shared/XPC/
├── AfterTalkDSIProtocol.swift      # New DSI protocol
├── AfterTalkDDPProtocol.swift      # New DDP protocol
├── AfterTalkMonitorProtocol.swift  # Monitor protocol (GUI app)
├── DDPTypes.swift                   # DDPAddress, DDPBindResult, DDPPacket
└── XPCConnection.swift              # Async/await wrapper (no dependencies)

Libraries/AFPProtocol/Transport/
└── XPCDSITransport.swift           # Client-side DSI over XPC

Libraries/AppleTalkCore/Transport/
└── XPCDDPTransport.swift           # Client-side DDP over XPC

Apps/AfterTalkHelper/
├── DSIHandler.swift                # Helper DSI implementation
├── DDPHandler.swift                # Helper DDP implementation
└── MonitorHandler.swift            # Helper monitor implementation
```

### Modified Files

```
Apps/AfterTalkHelper/AfterTalkHelper.swift       # New protocol registration
Apps/AfterTalkFS/Extension/AFPFileSystem.swift    # Use new transports
Apps/AfterTalkCLI/Services/XPCServiceFactory.swift  # Use new low-level protocols
Libraries/AFPSession/TransportFactory.swift       # Create XPC transports
Libraries/AFPProtocol/AppleTalk/ATPClient.swift   # Use DDPTransport protocol
Libraries/AFPProtocol/AppleTalk/ASPClient.swift   # Use ATPClient (verify)
Libraries/AFPProtocol/AppleTalk/AppleTalkTransport.swift  # Implement DDPTransport
Libraries/AFPProtocol/AppleTalk/AppleTalkPacketDispatcher.swift  # Use DDPTransport
```

### Deleted Files (Phase 9)

```
Libraries/Shared/XPC/AfterTalkHelperProtocol.swift
Libraries/Shared/XPC/XPCNetworkTransport.swift
Libraries/Shared/XPC/XPCServerInfo.swift      # Keep if MonitorProtocol still needs it
Libraries/Shared/XPC/XPCConnectionInfo.swift  # Keep if MonitorProtocol still needs it
Libraries/AFPProtocol/XPCTransport.swift
```

---

## Testing Strategy

### Unit Tests

1. **DSI framing tests**: Verify helper correctly frames/unframes DSI packets
2. **DDP routing tests**: Verify helper routes packets to correct socket
3. **ATP tests**: Client-side ATP retransmission, transaction matching
4. **ASP tests**: Client-side session management, sequence numbers
5. **NBP tests**: Client-side name lookup parsing

### Integration Tests

1. **DSI round-trip**: Client → XPC → Helper → TCP → Server → back
2. **DDP round-trip**: Client → XPC → Helper → EtherTalk → Mac → back
3. **Full AFP session**: Login, enumerate, read file, logout

### Validation

1. Compare packet captures between old and new implementations
2. Verify against real Mac OS 9 / netatalk servers
3. Test FSKit mount/unmount cycles
4. Test connection failure handling

---

## Migration Path

1. **Implement new protocols alongside old** (no breaking changes)
2. **Add feature flag** to switch between old/new XPC in FSKit
3. **Validate new implementation** with real servers
4. **Switch default** to new implementation
5. **Remove old implementation** after validation period

---

## Design Decisions

1. **Async XPC**: Implement custom async wrapper using `withCheckedThrowingContinuation`. No third-party dependencies.
2. **Error types**: Define custom error types for XPC layer, pass through underlying errors where appropriate.
3. **GUI monitoring**: Keep `AfterTalkMonitorProtocol` as a separate XPC protocol for log streaming and connection tracking.

---

## Estimated Effort

| Phase | Description | Complexity |
|-------|-------------|------------|
| 1 | Define protocols | Low |
| 2 | DSI handler | Low |
| 3 | DDP handler | Medium |
| 4 | XPC DSI transport | Low |
| 5 | XPC DDP transport | Low |
| 6 | Move ATP/ASP/NBP | High (most work) |
| 7 | Update FSKit | Medium |
| 8 | Update CLI | Low |
| 9 | Remove old code | Low |

Phase 6 is the bulk of the work — refactoring ATP/ASP/NBP to use a transport abstraction rather than direct EtherTalk access.
