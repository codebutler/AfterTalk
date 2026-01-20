# Linux Port Plan

## Goal

Add Linux support with minimal platform conditionals by using a factory pattern.

## Transport Support After Changes

| Transport | macOS | Linux |
|-----------|-------|-------|
| TCP/DSI   | ✓     | ✓     |
| UDP tunnel| ✓     | ✓     |
| EtherTalk | ✓     | ✓ (new AFPacketDevice) |

## Architecture

**Principle**: ALL `#if os(...)` conditionals go in ONE factory file.

```
Shared/AppleTalkCore/
├── PlatformNetworking.swift     # Protocol for MAC lookup
├── PlatformFactory.swift        # ONLY file with #if conditionals
├── Platform/
│   ├── DarwinNetworking.swift   # MAC via sockaddr_dl
│   └── LinuxNetworking.swift    # MAC via /sys/class/net
├── BPFDevice.swift              # macOS raw Ethernet (existing)
└── AFPacketDevice.swift         # Linux raw Ethernet (new)
```

## Factory Pattern

`PlatformFactory.swift` contains the ONLY `#if` conditionals:

```swift
public enum PlatformFactory {
    public static func createRawEthernetDevice(
        interface: String, promiscuous: Bool
    ) throws -> RawEthernetIO {
        #if os(macOS)
        return try BPFDevice(interfaceName: interface, promiscuous: promiscuous)
        #elseif os(Linux)
        return try AFPacketDevice(interfaceName: interface, promiscuous: promiscuous)
        #endif
    }

    public static func macAddress(for interface: String) throws -> [UInt8] {
        #if os(macOS)
        return try DarwinNetworking.macAddress(for: interface)
        #elseif os(Linux)
        return try LinuxNetworking.macAddress(for: interface)
        #endif
    }
}
```

## Changes Required

### 1. Package.swift
- Remove `platforms: [.macOS(.v15)]` restriction
- Change local path to: `.package(url: "https://github.com/apple/swift-binary-parsing.git", branch: "main")`
- Remove `.linkedLibrary("pcap")`

### 2. Delete PcapDevice.swift
Not needed - pktap was only a debugging feature.

### 3. Create new files

| File | Purpose |
|------|---------|
| `PlatformNetworking.swift` | Protocol for MAC lookup |
| `PlatformFactory.swift` | Single factory with ALL #if conditionals |
| `Platform/DarwinNetworking.swift` | macOS MAC lookup via sockaddr_dl |
| `Platform/LinuxNetworking.swift` | Linux MAC lookup via /sys/class/net |
| `AFPacketDevice.swift` | Linux RawEthernetIO using AF_PACKET |

### 4. Update consumers to use PlatformFactory

```swift
// Before:
let device = try BPFDevice(interfaceName: interface, ...)

// After:
let device = try PlatformFactory.createRawEthernetDevice(interface: interface, ...)
```

Files to update:
- `Shared/AppleTalkCore/LocalAppleTalkService.swift`
- `Shared/AppleTalkCore/NIO/AppleTalkIOAdapter.swift`
- `Sources/ClassicShareCLI/NetworkInterfaces.swift`
- `Shared/AppleTalkCore/AppleTalkAddressAcquirer.swift`

### 5. Fix Darwin imports in UDP code

`Shared/AppleTalkCore/AppleTalkUDPTunnelService.swift`:
- Change `import Darwin` to conditional import
- Change `Darwin.close()` to `close()`

### 6. Create Dockerfile

```dockerfile
FROM swift:6.0
WORKDIR /app
COPY . .
RUN swift build 2>&1; exit 0
```

## Verification

```bash
docker build -t classicshare-linux-test .
```

Review output for remaining compilation errors.

## Benefits of This Architecture

1. **One file with conditionals** - easy to audit, test, maintain
2. **Platform files are clean** - no `#if` in implementations
3. **Easy to add platforms** - just add folder + update factory
4. **Testable** - can mock protocols for unit tests
