# Plan: Unify All Transports via XPC I/O Proxy

## Goal
One consistent architecture for TCP, AppleTalk, and UDP: XPC provides raw I/O, clients do ALL protocol logic. Helper becomes a "dumb" socket proxy.

## XPC Overhead Analysis
- **Per-call latency**: ~0.5-2ms round-trip (Mach messaging)
- **TCP impact**: 1-10% of total (network latency dominates at 10-100ms)
- **AppleTalk impact**: 5-20% of total (LAN latency is 1-10ms)
- **Verdict**: Acceptable for simplicity gains

## Current Architecture (Mixed Approaches)

```
Standalone CLI:
  TCP:       CLI → DSISession → NIO → TCP socket
  AppleTalk: CLI → AppleTalkTransport → LocalAppleTalkService → BPF
  UDP:       CLI → AppleTalkTransport → UDPTunnelService → UDP socket

FSKit (XPC):
  TCP:       FSKit → XPCTransport → [XPC] → Helper → DSISession → TCP
                                                  ↑
                                         Helper does DSI logic!
  AppleTalk: FSKit → XPCTransport → [XPC] → Helper → AppleTalkTransport → BPF
                                                  ↑
                                         Helper does ASP/ATP logic!
```

**Problem**: Three different I/O implementations, two code paths (standalone vs XPC), duplicated protocol logic in helper.

## Proposed Architecture: Unified I/O Proxy

```
Standalone mode (no change):
  TCP:       CLI → DSISession → NIO → TCP socket
  AppleTalk: CLI → AppleTalkTransport → LocalAppleTalkService → BPF
  UDP:       CLI → AppleTalkTransport → UDPTunnelService → UDP socket

XPC mode (unified):
  TCP:       CLI → DSISession → XPCStreamIO → [XPC] → Helper → TCP socket
  AppleTalk: CLI → AppleTalkTransport → XPCDatagramIO → [XPC] → Helper → BPF
  UDP:       CLI → AppleTalkTransport → XPCDatagramIO → [XPC] → Helper → UDP socket
                                                                 ↑
                                                      Helper ONLY proxies I/O!
```

**Key insight**: XPC provides two I/O abstractions:
- `XPCStreamIO` - for TCP (connect, send bytes, recv bytes)
- `XPCDatagramIO` - for AppleTalk/UDP (sendDDP, readDDP)

**Benefits**:
- Same client code for standalone and XPC modes
- DSISession doesn't know if it's using local TCP or XPC
- AppleTalkTransport doesn't know if it's using local BPF or XPC
- No duplicate protocol logic in helper (no DSI, no ASP/ATP)
- All features work everywhere (watch mode, discovery, etc.)

## What Changes

### 1. New XPC I/O Protocol

**File**: `Shared/XPC/ClassicShareIOProtocol.swift` (NEW)

```swift
@objc public protocol ClassicShareIOProtocol {
    // Stream I/O (for TCP)
    func openStream(host: String, port: UInt16, reply: @escaping (Bool, String?) -> Void)
    func closeStream(reply: @escaping () -> Void)
    func sendStream(_ data: Data, reply: @escaping (Bool, String?) -> Void)
    func recvStream(maxLength: Int, reply: @escaping (Data?, String?) -> Void)

    // Datagram I/O (for AppleTalk BPF and UDP)
    func openDatagram(interface: String, mode: String, reply: @escaping (Bool, String?) -> Void)
    // mode: "bpf" for AppleTalk, "udp:host:port" for UDP tunnel
    func closeDatagram(reply: @escaping () -> Void)
    func setLocalAddress(network: UInt16, node: UInt8, reply: @escaping (Bool, String?) -> Void)
    func sendDatagram(destNet: UInt16, destNode: UInt8, destSocket: UInt8,
                      srcSocket: UInt8, protocolType: UInt8, payload: Data,
                      reply: @escaping (Bool, String?) -> Void)
    func recvDatagram(reply: @escaping (Data?, UInt16, UInt8, UInt8, UInt8, UInt8, UInt8, String?) -> Void)
    // Returns: (payload, srcNet, srcNode, srcSocket, dstNet, dstNode, dstSocket, protocolType, error)
}
```

### 2. Create XPC I/O Implementations

**File**: `Shared/AppleTalkCore/XPCDatagramIO.swift` (NEW)
```swift
#if os(macOS)
/// AppleTalkDatagramIO that proxies through XPC to helper daemon
public actor XPCDatagramIO: AppleTalkDatagramIO {
    private let proxy: ClassicShareIOProtocol

    public func open(interface: String, promiscuous: Bool) async throws {
        try await withCheckedThrowingContinuation { cont in
            proxy.openDatagram(interface: interface, mode: "bpf") { ok, err in
                if ok { cont.resume() }
                else { cont.resume(throwing: XPCIOError.failed(err ?? "Unknown")) }
            }
        }
    }

    public func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8,
                        protocolType: UInt8, payload: Data) async throws {
        // ... proxy call
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        // ... proxy call, reconstruct AppleTalkDatagram from response
    }
}
#endif
```

**File**: `Sources/AFPProtocol/XPCStreamIO.swift` (NEW)
```swift
#if os(macOS)
/// TCP stream I/O that proxies through XPC to helper daemon
public actor XPCStreamIO {
    private let proxy: ClassicShareIOProtocol

    public func connect(host: String, port: UInt16) async throws { ... }
    public func send(_ data: Data) async throws { ... }
    public func recv(maxLength: Int) async throws -> Data { ... }
    public func close() async { ... }
}
#endif
```

### 3. Update DSISession to use abstract I/O

**File**: `Sources/AFPProtocol/DSI/DSISession.swift`

Currently uses NIO directly. Add protocol abstraction:
```swift
protocol StreamIO: Sendable {
    func connect() async throws
    func send(_ data: Data) async throws
    func recv() async throws -> Data
    func close() async
}

// NIOStreamIO - current NIO implementation
// XPCStreamIO - proxies through helper
```

### 4. Update Helper to implement I/O proxy

**File**: `ClassicShareHelper/ClassicShareHelper.swift`

```swift
// Per-connection I/O state
private var streamSocket: NWConnection?  // For TCP
private var datagramIO: LocalAppleTalkService?  // For BPF
private var udpSocket: NWConnection?  // For UDP

// Implement ClassicShareIOProtocol
func openStream(host: String, port: UInt16, reply: @escaping (Bool, String?) -> Void) {
    let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    conn.start(queue: .main)
    // ... handle connection state
    self.streamSocket = conn
    reply(true, nil)
}

func sendStream(_ data: Data, reply: @escaping (Bool, String?) -> Void) {
    streamSocket?.send(content: data, completion: .contentProcessed { error in
        reply(error == nil, error?.localizedDescription)
    })
}

func openDatagram(interface: String, mode: String, reply: @escaping (Bool, String?) -> Void) {
    Task {
        if mode == "bpf" {
            let io = LocalAppleTalkService()
            try await io.open(interface: interface, promiscuous: true)
            self.datagramIO = io
            reply(true, nil)
        } else if mode.hasPrefix("udp:") {
            // Parse host:port, create UDP socket
            // ...
        }
    }
}
```

### 5. Remove high-level protocol code from Helper

**Delete from helper**:
- `DSISession` usage (replaced by stream proxy)
- `AppleTalkTransport` usage (replaced by datagram proxy)
- `ASPClient` (client does this now)
- `connectTCP`, `connectAppleTalk`, `sendAFPCommand` methods

**Keep in helper**:
- XPC connection management
- I/O proxy methods only

## Trade-offs

**Pros:**
- ONE consistent architecture for all transports (TCP, AppleTalk, UDP)
- Same client code for standalone and XPC modes
- Helper becomes trivially simple ("socket proxy")
- All features work everywhere (watch mode, discovery, etc.)
- Easy to add Linux dbus support (same I/O protocol)
- Easier to debug (protocol logic always runs in client)

**Cons:**
- XPC overhead for TCP (~1-10% latency increase)
- XPC overhead for AppleTalk (~5-20% latency increase)
- More complex DSISession refactoring (abstract away NIO)
- Larger change than AppleTalk-only approach

## Implementation Order

### Phase 1: XPC I/O Protocol
1. Create `ClassicShareIOProtocol.swift` with stream + datagram methods
2. Implement I/O proxy in `ClassicShareHelper.swift`
3. Test helper I/O directly

### Phase 2: Datagram I/O (AppleTalk/UDP)
4. Create `XPCDatagramIO` implementing `AppleTalkDatagramIO`
5. Update `XPCServiceFactory` to use `XPCDatagramIO`
6. Test AppleTalk over XPC: `csafp --mode xpc talk discover`

### Phase 3: Stream I/O (TCP)
7. Create `StreamIO` protocol abstraction
8. Refactor `DSISession` to use `StreamIO` instead of NIO directly
9. Create `NIOStreamIO` (current behavior) and `XPCStreamIO`
10. Test TCP over XPC: `csafp --mode xpc afp connect --host ...`

### Phase 4: FSKit Update
11. Update FSKit to use `AppleTalkTransport` + `XPCDatagramIO` or `DSISession` + `XPCStreamIO`
12. Remove old high-level XPC methods from helper
13. Test FSKit mount

### Phase 5: Cleanup
14. Remove `XPCTransport.swift` (no longer needed)
15. Remove old protocol methods from helper
16. Update documentation

## Files to Modify

| File | Change |
|------|--------|
| `Shared/XPC/ClassicShareIOProtocol.swift` | **NEW**: Unified I/O protocol |
| `Shared/AppleTalkCore/XPCDatagramIO.swift` | **NEW**: AppleTalkDatagramIO over XPC |
| `Sources/AFPProtocol/StreamIO.swift` | **NEW**: Stream I/O abstraction |
| `Sources/AFPProtocol/XPCStreamIO.swift` | **NEW**: TCP stream over XPC |
| `Sources/AFPProtocol/NIOStreamIO.swift` | **NEW**: Extract NIO impl from DSISession |
| `Sources/AFPProtocol/DSI/DSISession.swift` | Use StreamIO abstraction |
| `ClassicShareHelper/ClassicShareHelper.swift` | Implement I/O proxy, remove protocol logic |
| `Sources/ClassicShareCLI/XPCServiceFactory.swift` | Use XPCDatagramIO |
| `ClassicShareFS/ClassicShareFSVolume.swift` | Use new I/O abstractions |
| `Sources/AFPProtocol/XPCTransport.swift` | **REMOVE** |

## Verification

### Phase 2: AppleTalk over XPC
```bash
swift build

# Standalone mode (unchanged)
.build/debug/csafp --mode standalone talk discover
.build/debug/csafp --mode standalone talk discover --watch

# XPC mode - AppleTalk now uses I/O proxy
.build/debug/csafp --mode xpc talk discover
.build/debug/csafp --mode xpc talk discover --watch  # Now works!
.build/debug/csafp --mode xpc afp connect --transport ethertalk --interface vmenet0 \
  --host 65280.226.254 --user eric --pass password
```

### Phase 3: TCP over XPC
```bash
# Standalone TCP (unchanged)
.build/debug/csafp afp connect --host 192.168.180.103 --user User --pass password

# XPC mode TCP - uses stream I/O proxy
.build/debug/csafp --mode xpc afp connect --host 192.168.180.103 --user User --pass password
```

### Phase 4: FSKit
```bash
# Rebuild and install
xcodebuild -project ClassicShare.xcodeproj -scheme ClassicShare -configuration Debug build
sudo ./install-daemon.sh
# Toggle extension in System Settings

# Test TCP mount
mount -F -t csafp "csafp://User:password@192.168.180.103:548/" /tmp/afpmount
ls /tmp/afpmount
umount /tmp/afpmount

# Test AppleTalk mount (if supported)
mount -F -t csafp "csafp://User:password@65280.226.254/" /tmp/afpmount
ls /tmp/afpmount
umount /tmp/afpmount
```

### Benchmark (Optional)
Compare latency before/after for XPC overhead:
```bash
# Before: Direct TCP
time .build/debug/csafp afp connect --host 192.168.180.103 -u User -P password -c "ls"

# After: XPC TCP
time .build/debug/csafp --mode xpc afp connect --host 192.168.180.103 -u User -P password -c "ls"
```
