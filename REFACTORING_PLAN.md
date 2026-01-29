# CLI to Library Refactoring Plan

## Overview

This plan extracts CLI functionality into reusable libraries, enabling a future GUI app to share the same core features. The goal is a clean separation between:

- **Core Libraries** - Protocol implementations, business logic, transport layers
- **High-Level API** - Session management, discovery, server orchestration
- **UI Layer** - CLI commands, terminal display, GUI views (future)

## Current State Analysis

### Strengths
- `AFPProtocol` library already well-structured with clean `AFPClient` API
- `SMBServer` and `WebDAVServer` are separate library targets
- `NetworkTransport` enum provides unified transport abstraction
- Good separation of protocol concerns (AFP, ASP, ATP, DSI)

### Problems to Address
1. **AFPServer in CLI** - Server logic (~1,500 lines) trapped in `Apps/AfterTalkCLI/AFPServer/`
2. **Discovery utilities in CLI** - NBP/AARP helpers in `Apps/AfterTalkCLI/AppleTalk/`
3. **REPL commands mix concerns** - Data retrieval + terminal formatting in same functions
4. **No high-level session API** - `CLIState` is CLI-specific, not reusable
5. **ServiceFactory in CLI** - Mode switching logic could be more generic

---

## Phase 1: Extract AFP Server Library

**Goal**: Move AFP server implementation to a reusable library.

### Files to Move
```
Apps/AfterTalkCLI/AFPServer/
├── AFPServerCore.swift          → Libraries/AFPServer/AFPServerCore.swift
├── AFPSessionHandler.swift      → Libraries/AFPServer/AFPSessionHandler.swift
├── AFPServerVolume.swift        → Libraries/AFPServer/Volume/AFPServerVolume.swift
├── AFPServerHandlers.swift      → Libraries/AFPServer/Handlers/AFPServerHandlers.swift
├── AFPServerVolumeHandlers.swift→ Libraries/AFPServer/Handlers/VolumeHandlers.swift
├── AFPServerForkHandlers.swift  → Libraries/AFPServer/Handlers/ForkHandlers.swift
├── AFPServerCatalogHandlers.swift→Libraries/AFPServer/Handlers/CatalogHandlers.swift
├── AFPServerDesktopHandlers.swift→Libraries/AFPServer/Handlers/DesktopHandlers.swift
├── AFPBackend.swift             → Libraries/AFPServer/Backend/AFPBackend.swift
├── LocalAFPBackend.swift        → Libraries/AFPServer/Backend/LocalAFPBackend.swift
├── ASPServer.swift              → Libraries/AFPServer/Transport/ASPServer.swift
├── ATPServer.swift              → Libraries/AFPServer/Transport/ATPServer.swift
└── NBPRegistrar.swift           → Libraries/AFPServer/Transport/NBPRegistrar.swift
```

### New Library Structure
```
Libraries/AFPServer/
├── AFPServerCore.swift          # Main server actor (public API)
├── AFPServerConfig.swift        # Configuration types (NEW)
├── Session/
│   └── AFPSessionHandler.swift
├── Volume/
│   └── AFPServerVolume.swift
├── Handlers/
│   ├── AFPServerHandlers.swift
│   ├── VolumeHandlers.swift
│   ├── ForkHandlers.swift
│   ├── CatalogHandlers.swift
│   └── DesktopHandlers.swift
├── Backend/
│   ├── AFPBackend.swift         # Protocol for storage backends
│   └── LocalAFPBackend.swift    # Local filesystem backend
└── Transport/
    ├── ASPServer.swift
    ├── ATPServer.swift
    └── NBPRegistrar.swift
```

### Public API Design
```swift
// Libraries/AFPServer/AFPServerCore.swift
public actor AFPServer {
    public init(config: AFPServerConfig)
    public func start() async throws
    public func stop() async
    public func addVolume(_ volume: AFPServerVolume) async
}

// Libraries/AFPServer/AFPServerConfig.swift
public struct AFPServerConfig: Sendable {
    public var serverName: String
    public var transport: NetworkTransport
    public var users: [AFPUser]
    public var guestAccess: Bool
}
```

### Changes to CLI
```swift
// Apps/AfterTalkCLI/Commands/AFPServeCommand.swift
// Now just imports AFPServer and calls it
import AFPServer

func run() async throws {
    let config = AFPServerConfig(...)
    let server = AFPServer(config: config)
    try await server.start()
}
```

### Package.swift Changes
```swift
.library(name: "AFPServer", targets: ["AFPServer"]),

.target(
    name: "AFPServer",
    dependencies: ["AFPProtocol", "AppleTalkCore", "Shared", "Utilities"],
    path: "Libraries/AFPServer"
),
```

---

## Phase 2: Extract Discovery & Address Utilities

**Goal**: Make NBP discovery, AARP resolution, and address parsing available as library APIs.

### Files to Move
```
Apps/AfterTalkCLI/AppleTalk/
├── AppleTalkDiscovery.swift     → Libraries/AppleTalkCore/Discovery/NBPDiscovery.swift
├── AppleTalkAddressParser.swift → Libraries/AppleTalkCore/Discovery/AddressParser.swift
├── AppleTalkResolver.swift      → Libraries/AppleTalkCore/Discovery/AARPResolver.swift
└── AppleTalkHelper.swift        → Libraries/AppleTalkCore/Discovery/Utilities.swift
```

### New Library Structure
```
Libraries/AppleTalkCore/
├── (existing files...)
├── Discovery/
│   ├── NBPDiscovery.swift       # Server discovery via NBP
│   ├── AARPResolver.swift       # Address resolution
│   ├── AddressParser.swift      # AppleTalk address parsing
│   └── DiscoveryTypes.swift     # DiscoveredServer, etc. (NEW)
```

### Public API Design
```swift
// Libraries/AppleTalkCore/Discovery/NBPDiscovery.swift
public actor NBPDiscovery {
    public init(interface: String)

    /// Discover servers matching the NBP tuple
    public func discover(
        name: String = "=",
        type: String = "AFPServer",
        zone: String = "*"
    ) -> AsyncThrowingStream<DiscoveredServer, Error>

    /// One-shot lookup
    public func lookup(
        name: String,
        type: String,
        zone: String = "*"
    ) async throws -> [DiscoveredServer]
}

// Libraries/AppleTalkCore/Discovery/DiscoveryTypes.swift
public struct DiscoveredServer: Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let type: String
    public let zone: String
    public let address: AppleTalkAddress
    public let macAddress: MACAddress?
}

public struct AppleTalkAddress: Sendable, Hashable, CustomStringConvertible {
    public let network: UInt16
    public let node: UInt8
    public let socket: UInt8
}

// Libraries/AppleTalkCore/Discovery/AddressParser.swift
public struct AddressParser {
    /// Parse "net.node.socket" or "net.node" format
    public static func parse(_ string: String) throws -> AppleTalkAddress

    /// Parse NBP tuple "name:type@zone"
    public static func parseNBPTuple(_ string: String) throws -> NBPTuple
}
```

### Changes to CLI
```swift
// Apps/AfterTalkCLI/Commands/TalkDiscoverCommand.swift
import AppleTalkCore

func run() async throws {
    let discovery = NBPDiscovery(interface: options.interface)
    for try await server in discovery.discover(type: "AFPServer") {
        // Terminal display logic stays in CLI
        print(formatServerForTerminal(server))
    }
}
```

---

## Phase 3: Create High-Level Session Library

**Goal**: Extract session management into a reusable library that both CLI and GUI can use.

### New Library: AFPSession
```
Libraries/AFPSession/
├── AFPSession.swift             # High-level session wrapper
├── AFPSessionConfig.swift       # Connection configuration
├── AFPSessionState.swift        # Session state management
├── VolumeNavigator.swift        # Volume/directory navigation
├── FileOperations.swift         # High-level file operations
└── ProgressReporting.swift      # Progress callback protocol
```

### Public API Design
```swift
// Libraries/AFPSession/AFPSession.swift
public actor AFPSession {
    public let config: AFPSessionConfig
    public private(set) var state: AFPSessionState

    public init(config: AFPSessionConfig)

    // Connection lifecycle
    public func connect() async throws
    public func disconnect() async
    public var isConnected: Bool { get async }

    // Volume operations
    public func listVolumes() async throws -> [AFPVolume]
    public func openVolume(_ name: String) async throws -> OpenVolume
    public func closeVolume(_ volume: OpenVolume) async throws

    // Navigation
    public var currentVolume: OpenVolume? { get async }
    public var currentPath: String { get async }
    public func changeDirectory(_ path: String) async throws
    public func listDirectory() async throws -> [AFPFileInfo]

    // File operations with progress
    public func download(
        _ remotePath: String,
        to localPath: String,
        progress: ProgressHandler?
    ) async throws

    public func upload(
        _ localPath: String,
        to remotePath: String,
        progress: ProgressHandler?
    ) async throws

    public func delete(_ path: String) async throws
    public func createDirectory(_ path: String) async throws
    public func move(from: String, to: String) async throws
    public func getInfo(_ path: String) async throws -> AFPFileInfo
}

// Libraries/AFPSession/AFPSessionConfig.swift
public struct AFPSessionConfig: Sendable {
    public var transport: NetworkTransport
    public var username: String?
    public var password: String?
    public var initialVolume: String?

    public init(
        transport: NetworkTransport,
        username: String? = nil,
        password: String? = nil,
        initialVolume: String? = nil
    )
}

// Libraries/AFPSession/ProgressReporting.swift
public protocol ProgressHandler: Sendable {
    func update(bytesTransferred: Int64, totalBytes: Int64?)
    func complete()
    func failed(_ error: Error)
}
```

### Current CLIState vs New AFPSession

| CLIState (Current) | AFPSession (New) |
|--------------------|------------------|
| CLI-specific | Reusable across apps |
| Terminal output mixed in | No UI dependencies |
| Weak session tracking | Strong state management |
| Limited error recovery | Reconnection support |

### Changes to CLI
```swift
// Apps/AfterTalkCLI/Session/CLIState.swift
// Becomes a thin wrapper around AFPSession
import AFPSession

final class CLIState {
    let session: AFPSession
    let terminal: TerminalOutput  // CLI-specific

    init(config: AFPSessionConfig) {
        self.session = AFPSession(config: config)
        self.terminal = TerminalOutput()
    }
}
```

---

## Phase 4: Refactor REPL Commands

**Goal**: Separate data operations from terminal display.

### Current Problem
```swift
// Current: LsCommand.swift mixes everything
func run() async throws {
    let entries = try await state.client.enumerateDirectory(...)

    // 100+ lines of terminal formatting
    for entry in entries {
        let icon = IconDisplay.render(entry)
        let colors = TerminalColors.forType(entry)
        print(...)
    }
}
```

### Solution: Command + Presenter Pattern
```swift
// After refactoring

// Libraries/AFPSession/FileOperations.swift
// Pure data operation
extension AFPSession {
    public func listDirectory() async throws -> [AFPFileInfo]
}

// Apps/AfterTalkCLI/Presenters/DirectoryPresenter.swift
// Terminal-specific display
struct DirectoryPresenter {
    let options: LsOptions

    func present(_ entries: [AFPFileInfo], to terminal: TerminalOutput) {
        // All formatting logic here
    }
}

// Apps/AfterTalkCLI/Commands/REPL/LsCommand.swift
// Thin coordinator
func run() async throws {
    let entries = try await state.session.listDirectory()
    DirectoryPresenter(options: options).present(entries, to: state.terminal)
}
```

### Files to Create
```
Apps/AfterTalkCLI/Presenters/
├── DirectoryPresenter.swift     # ls output formatting
├── FileInfoPresenter.swift      # stat output formatting
├── VolumePresenter.swift        # df output formatting
├── TransferPresenter.swift      # get/put progress display
└── DiscoveryPresenter.swift     # discover output formatting
```

### Benefits
- REPL commands become thin (~10-20 lines each)
- GUI app can use same `AFPSession` with different presenters
- Terminal logic is isolated and testable
- Easy to add new output formats (JSON, etc.)

---

## Phase 5: Consolidate Transport Factory

**Goal**: Create a unified way to create transports/sessions across modes.

### New Library Structure
```
Libraries/AFPSession/
├── (existing files...)
├── Transport/
│   ├── TransportFactory.swift   # Creates appropriate transport
│   ├── TransportMode.swift      # Standalone vs XPC mode
│   └── XPCClientTransport.swift # XPC transport (macOS)
```

### Public API Design
```swift
// Libraries/AFPSession/Transport/TransportFactory.swift
public struct TransportFactory {
    public enum Mode {
        case standalone  // Direct network access
        case xpc         // Via helper daemon (macOS)
    }

    public static func createSession(
        config: AFPSessionConfig,
        mode: Mode = .standalone
    ) async throws -> AFPSession

    public static func createDiscovery(
        interface: String,
        mode: Mode = .standalone
    ) async throws -> NBPDiscovery
}
```

### Changes to CLI
```swift
// Apps/AfterTalkCLI/Commands/AFPConnectCommand.swift
let mode: TransportFactory.Mode = options.useXPC ? .xpc : .standalone
let session = try await TransportFactory.createSession(config: config, mode: mode)
```

---

## Phase 6: Package Organization

### Final Library Structure
```
Libraries/
├── AFPProtocol/                 # Low-level AFP protocol (existing)
│   ├── AFP/
│   ├── AppleTalk/
│   ├── Authentication/
│   └── DSI/
├── AppleTalkCore/               # Transport layer (expanded)
│   ├── BPF/
│   ├── EtherTalk/
│   ├── UDP/
│   └── Discovery/               # NEW: NBP/AARP utilities
├── AFPSession/                  # NEW: High-level session API
│   ├── AFPSession.swift
│   ├── AFPSessionConfig.swift
│   ├── VolumeNavigator.swift
│   ├── FileOperations.swift
│   └── Transport/
├── AFPServer/                   # NEW: Server library
│   ├── AFPServerCore.swift
│   ├── Session/
│   ├── Volume/
│   ├── Handlers/
│   ├── Backend/
│   └── Transport/
├── SMBServer/                   # SMB server (existing)
├── WebDAVServer/                # WebDAV server (existing)
├── Shared/                      # Common types (existing)
└── Utilities/                   # File utilities (existing)
```

### Package.swift Products
```swift
let package = Package(
    name: "ClassicShare",
    products: [
        // Core protocol library
        .library(name: "AFPProtocol", targets: ["AFPProtocol"]),

        // High-level client session (NEW - primary API for apps)
        .library(name: "AFPSession", targets: ["AFPSession"]),

        // Server libraries
        .library(name: "AFPServer", targets: ["AFPServer"]),
        .library(name: "SMBServer", targets: ["SMBServer"]),
        .library(name: "WebDAVServer", targets: ["WebDAVServer"]),

        // Low-level transport (for advanced use)
        .library(name: "AppleTalkCore", targets: ["AppleTalkCore"]),
    ],
    targets: [
        // ... target definitions
    ]
)
```

### Dependency Graph
```
                    ┌─────────────┐
                    │   Shared    │
                    └──────┬──────┘
                           │
              ┌────────────┼────────────┐
              ▼            ▼            ▼
        ┌──────────┐ ┌──────────┐ ┌──────────┐
        │Utilities │ │AppleTalk │ │   DSI    │
        └────┬─────┘ │  Core    │ │(in AFP)  │
             │       └────┬─────┘ └────┬─────┘
             │            │            │
             └────────────┼────────────┘
                          ▼
                   ┌────────────┐
                   │AFPProtocol │
                   └──────┬─────┘
                          │
          ┌───────────────┼───────────────┐
          ▼               ▼               ▼
    ┌──────────┐   ┌──────────┐   ┌──────────┐
    │AFPSession│   │AFPServer │   │SMBServer │
    └──────────┘   └──────────┘   └──────────┘
          │               │               │
          └───────────────┼───────────────┘
                          ▼
                   ┌──────────────┐
                   │ CLI / GUI    │
                   │ Application  │
                   └──────────────┘
```

---

## Implementation Order

### Batch 1: Foundation (Low Risk)
1. **Phase 2** - Extract Discovery utilities to AppleTalkCore
   - Low coupling, easy to test
   - Immediate benefit for CLI cleanup

### Batch 2: Server Extraction (Medium Risk)
2. **Phase 1** - Extract AFPServer library
   - Larger change but isolated functionality
   - Enables server reuse in other contexts

### Batch 3: Session Layer (Higher Risk)
3. **Phase 3** - Create AFPSession library
   - Core architectural change
   - Requires careful API design
4. **Phase 5** - Consolidate TransportFactory
   - Depends on AFPSession

### Batch 4: CLI Cleanup (Low Risk)
5. **Phase 4** - Refactor REPL commands
   - Can be done incrementally per command
   - Pure refactoring, no new features

### Batch 5: Finalize
6. **Phase 6** - Package organization
   - Update Package.swift
   - Documentation and examples

---

## Testing Strategy

### Unit Tests
- Each new library gets its own test target
- Mock transports for protocol testing
- Test session state transitions

### Integration Tests
- End-to-end tests against real AFP server
- Test all transports (TCP, EtherTalk)
- Verify CLI still works after each phase

### Migration Validation
- Run existing CLI tests after each phase
- Compare behavior before/after refactoring
- Performance benchmarks for file transfers

---

## Future GUI App Architecture

With these libraries extracted, a GUI app would look like:

```
Apps/ClassicShareGUI/
├── ClassicShareApp.swift        # SwiftUI App
├── Models/
│   ├── AppState.swift           # Observable app state
│   └── ConnectionManager.swift  # Manages AFPSession instances
├── Views/
│   ├── ServerBrowser.swift      # Uses NBPDiscovery
│   ├── FileBrowser.swift        # Uses AFPSession
│   ├── TransferProgress.swift   # Uses ProgressHandler
│   └── ServerView.swift         # Uses AFPServer (for hosting)
└── Services/
    └── BackgroundTransfer.swift # Background file operations
```

The GUI would import:
```swift
import AFPSession    // High-level client API
import AFPServer     // For hosting volumes
import AppleTalkCore // For discovery
```

---

## Risk Mitigation

| Risk | Mitigation |
|------|------------|
| Breaking existing CLI | Keep CLI working at each phase; integration tests |
| API design mistakes | Start with internal API; make public after validation |
| Performance regression | Benchmark file transfers before/after |
| Scope creep | Strict phase boundaries; no new features during refactor |

---

## Success Criteria

1. CLI works identically after refactoring
2. All library APIs are documented with examples
3. New test coverage for extracted libraries
4. GUI app can be built using only library imports
5. No circular dependencies between libraries
6. Each library can be built independently

---

## Estimated Effort

| Phase | Complexity | Files Changed |
|-------|------------|---------------|
| Phase 1: AFPServer | Medium | ~15 files moved, Package.swift |
| Phase 2: Discovery | Low | ~5 files moved |
| Phase 3: AFPSession | High | ~10 new files, CLI changes |
| Phase 4: REPL | Medium | ~20 files refactored |
| Phase 5: Transport | Low | ~3 new files |
| Phase 6: Package | Low | Package.swift, docs |

---

## Open Questions

1. **XPC Mode**: Should XPC transport be in AFPSession or separate library?
2. **Error Types**: Unified error type across libraries or library-specific?
3. **Logging**: Should libraries use swift-log or callback-based logging?
4. **Async Sequences**: Use AsyncStream or custom AsyncSequence types?

---

## Next Steps

After plan approval:
1. Create feature branch `refactor/cli-to-library`
2. Start with Phase 2 (Discovery extraction) as proof of concept
3. Validate approach before larger changes
4. Proceed through phases in order
