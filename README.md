# ClassicShare

A native macOS application for mounting AFP shares from vintage Macs running System 7, 8, or 9.

## Overview

ClassicShare allows modern Macs to connect to Classic Mac OS file servers using AFP 2.1/2.2, filling the gap left when Apple removed legacy AFP support from macOS.

**Key Features:**
- Pure Swift implementation with no third-party dependencies
- FSKit integration for first-class Finder volume support
- Support for AFP 2.1 and 2.2 (Classic Mac OS)
- Guest and password authentication
- Resource fork access via extended attributes
- MacRoman filename encoding

## Requirements

- macOS 26 (Tahoe) or later
- A vintage Mac running System 7, 8, or 9 with Personal File Sharing enabled
- Network connectivity between the Macs (TCP/IP)

## Installation

### From the Mac App Store

*(Coming soon)*

### Building from Source

```bash
git clone https://github.com/yourusername/ClassicShare.git
cd ClassicShare
open ClassicShare.xcodeproj
```

Build the project in Xcode (⌘B).

## Usage

### Connecting to a Server

1. Launch ClassicShare
2. Click "Connect to Server" or press ⌘K
3. Enter the IP address of your vintage Mac
4. Choose guest access or enter credentials
5. Select a volume to mount

### CLI Examples

List AppleTalk servers (Chooser-like):

```bash
afp --list-servers --transport ethertalk
```

Connect via EtherTalk using a server address (net.node.socket):

```bash
afp --transport ethertalk --host 0.42.4 --interface en0
```

### Finding Your Vintage Mac's IP Address

On your Classic Mac:
1. Open the **TCP/IP** control panel (Apple Menu → Control Panels)
2. Note the IP Address shown

### Enabling File Sharing on Classic Mac OS

1. Open **File Sharing** control panel
2. Enter an Owner Name and Password
3. Click **Start** to enable sharing
4. Select folders to share via File → Sharing

## Architecture

```
ClassicShare.app
├── ClassicShareFS.appex    # FSKit file system extension
│   ├── DSI Session       # TCP connection management
│   ├── AFP Client        # Protocol implementation
│   └── FSVolume          # Finder integration
└── Main App              # SwiftUI interface
```

## Supported Features

### Authentication Methods
- ✅ No User Authent (Guest)
- ✅ Cleartxt Passwrd
- ✅ Randnum Exchange
- ❌ DHX/DHX2 (AFP 3.x only)

### File Operations
- ✅ Browse directories
- ✅ Read files
- ✅ Write files
- ✅ Create files/folders
- ✅ Delete files/folders
- ✅ Rename files/folders
- ✅ Resource fork access

### Not Supported
- AFP 3.x features (Unicode filenames, >2GB files)
- Bonjour discovery (manual IP entry only)

### Experimental
- AppleTalk (DDP) over EtherTalk via a privileged XPC helper

## Testing

### Unit Tests

```bash
swift test
```

### Integration Tests

Requires an AFP server (Basilisk II, SheepShaver, or Netatalk):

```bash
AFP_TEST_HOST=192.168.1.100 swift test --filter AFPServerTests
```

See [Testing-With-Basilisk.md](Documentation/Testing-With-Basilisk.md) for emulator setup.

## AppleTalk (EtherTalk) Notes

AppleTalk support uses raw EtherTalk frames and requires a privileged XPC helper
to access BPF. The CLI can list AppleTalk servers with:

```bash
afp --list-servers --transport ethertalk
```

## Project Structure

```
ClassicShare/
├── ClassicShare/           # Main app (SwiftUI)
│   ├── App/              # App entry point
│   ├── Views/            # UI views
│   ├── Models/           # Data models
│   └── Services/         # Business logic
├── ClassicShareFS/         # FSKit extension
│   ├── Extension/        # FSKit entry point
│   ├── Protocol/         # AFP/DSI implementation
│   │   ├── DSI/          # Data Stream Interface
│   │   ├── AFP/          # Apple Filing Protocol
│   │   └── Authentication/
│   ├── FileSystem/       # FSKit volume/item
│   └── Utilities/        # Helpers
├── Shared/               # Shared code
├── Tests/                # Unit & integration tests
└── Documentation/        # Protocol notes
```

## Contributing

Contributions are welcome! Please read the protocol documentation in the `Documentation/` folder before implementing new features.

### Areas for Contribution

- [ ] Subnet scanning for server discovery
- [ ] Better error messages for common issues
- [ ] Finder sidebar integration
- [ ] Menu bar app mode
- [ ] Automatic reconnection

## License

[Your license here]

## Acknowledgments

- Apple's [Inside AppleTalk](https://developer.apple.com/library/archive/documentation/mac/pdf/Networking/AppleTalk_Filing_Protocol.pdf) documentation
- The [Netatalk](https://netatalk.io/) project for protocol reference
- The Mac emulation community

## See Also

- [AFP Protocol Notes](Documentation/AFP-Protocol-Notes.md)
- [Testing with Basilisk II](Documentation/Testing-With-Basilisk.md)
