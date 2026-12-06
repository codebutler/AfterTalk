# AfterTalk

A toolkit for connecting modern systems to vintage Macs running Classic Mac OS (System 7, 8, or 9) via AFP and AppleTalk protocols.

## Overview

AfterTalk provides a complete AFP (Apple Filing Protocol) implementation in pure Swift, supporting both client and server functionality. It fills the gap left when Apple removed legacy AFP support from macOS, enabling modern Macs to communicate with Classic Mac file servers.

**Key Capabilities:**

- **Classic Mac OS 9 Platinum GUI (`AfterTalkGUI`)** - Multi-server, multi-volume spatial Finder, Chooser, Get Info, and ResEdit-style Resource Browser rendered with authentic Mac OS 9 Platinum WDEF/CDEF controls
- **AFP Client** - Connect to Classic Mac file servers via TCP/IP or native EtherTalk
- **AFP Server** - Share directories to Classic Macs via native AppleTalk
- **SMB Bridge** - Expose AFP volumes via SMB2/3 for Finder integration
- **WebDAV Bridge** - Proxy AFP volumes over HTTP/WebDAV
- **FSKit Extension** - Native Finder volume support (macOS 26+)
- **Classic Mac Driver** - UDP tunnel driver for System 7-9

## AfterTalkGUI (Classic Mac OS 9 Platinum Finder)

Build and launch the Platinum Finder/Chooser GUI on macOS:

```bash
swift run AfterTalkGUI
```

| Chooser | Finder Icon View |
| --- | --- |
| ![Chooser](docs/screenshots/gui/01-chooser.png) | ![Finder Icon View](docs/screenshots/gui/02-finder-icons.png) |

| Expandable List View | Get Info |
| --- | --- |
| ![Expandable List View](docs/screenshots/gui/03-finder-list.png) | ![Get Info](docs/screenshots/gui/04-get-info.png) |

| ResEdit-Style Resource Browser | MacRoman Text Viewer |
| --- | --- |
| ![Resource Browser](docs/screenshots/gui/05-resource-browser.png) | ![Text Viewer](docs/screenshots/gui/06-text-viewer-bondi.png) |

| Transfer Progress (Bondi Scheme) | Login |
| --- | --- |
| ![Transfer Progress](docs/screenshots/gui/09-progress.png) | ![Login](docs/screenshots/gui/07-login.png) |

## Requirements

- **Swift 6.2+** (uses `swift-binary-parsing` which requires Swift 6.2)
- **macOS 15+** for CLI tool
- **macOS 26 (Tahoe)** for FSKit app
- **Linux** - Swift 6.2+ (Ubuntu 22.04+), root privileges required for EtherTalk

## Installation

### Building from Source

```bash
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift build              # Debug build
swift build -c release   # Release build
```

The CLI binary will be at `.build/debug/aft` (or `.build/release/aft`).

### Xcode Project

The Xcode project is generated from `project.yml` using XcodeGen:

```bash
xcodegen generate
open AfterTalk.xcodeproj
```

## CLI Tool (aft)

```
aft [--log-level <level>] <command> [subcommand] [options]
```

### AppleTalk Operations

**Discover servers** (like the Chooser):
```bash
aft talk discover --interface vmenet0
aft talk discover --interface vmenet0 --watch  # Live monitoring
```

**Resolve address to MAC** (AARP lookup):
```bash
aft talk resolve --interface vmenet0 65280.226.254
```

### AFP Client

**Connect via TCP/IP (port 548):**
```bash
aft afp connect --host 192.168.1.100 --user Eric --pass password
```

**Connect via EtherTalk:**
```bash
# First discover available servers
aft talk discover --interface vmenet0

# Connect using discovered address
aft afp connect --transport ethertalk --interface vmenet0 \
  --host 65280.226.254 --user Eric --pass password
```

**Non-interactive mode:**
```bash
aft afp connect --host 192.168.1.100 --user Eric --pass password \
  --command "ls"

aft afp connect --host 192.168.1.100 --user Eric --pass password \
  --command "get RemoteFile.txt /tmp/local.txt"
```

### AFP Server

Share local directories to Classic Macs via native AppleTalk:

```bash
aft afp serve --transport ethertalk --interface vmenet0 \
  --name "My Server" --volume /path/to/share
```

### SMB Bridge

Expose AFP volumes via SMB2/3 for macOS Finder access:

```bash
aft smb serve --afp-host 192.168.1.100 --afp-user Eric --afp-pass password
```

Then connect in Finder via `smb://localhost:<port>/`

### WebDAV Bridge

Proxy AFP volumes over HTTP/WebDAV:

```bash
aft webdav serve --afp-host 192.168.1.100 --port 8080
```

### Interactive REPL Commands

When connected to an AFP server, the following commands are available:

| Command | Description |
|---------|-------------|
| `ls [-la] [path]` | List directory (`-a` show hidden, `-l` detailed) |
| `cd [path]` | Change directory |
| `cat <file>` | Display file contents |
| `get <remote> [local]` | Download file |
| `put <local> [remote]` | Upload file |
| `mkdir <path>` | Create directory |
| `rm <path>` | Delete file/directory |
| `mv <source> <target>` | Rename/move |
| `stat <path>` | Show file statistics |
| `df` | Show volume capacity/usage |
| `settype <file> <type> <creator>` | Set Mac file type/creator |
| `resdump <file> [type]` | Display resource fork |

## Supported Features

### Authentication Methods
- Guest access (No User Authent)
- Cleartext Password
- Randnum Exchange
- 2-Way Randnum Exchange

### Transport Protocols
- **TCP/DSI** - AFP over TCP port 548 (default)
- **EtherTalk** - Native AppleTalk over Ethernet via BPF
- **UDP Tunnel** - AppleTalk-over-UDP for Classic Mac driver

### File Operations
- Browse directories
- Read/write files with progress display
- Create/delete files and folders
- Rename and move items
- Resource fork access via extended attributes
- File type/creator preservation
- Desktop database (DTDB) support

### Protocol Support
- AFP 2.0, 2.1, 2.2 (Classic Mac OS)
- MacRoman filename encoding
- AppleDouble format

### Not Supported
- AFP 3.x features (Unicode filenames, >2GB files)
- DHX/DHX2 authentication (AFP 3.x only)
- Bonjour/mDNS discovery

## FSKit Extension (macOS 26+)

The FSKit extension provides native Finder integration. See [CLAUDE.md](CLAUDE.md) for detailed setup instructions.

```bash
# Mount an AFP volume in Finder
mount -F -t aft "aft://User:password@192.168.1.100:548/" /tmp/afpmount
```

## Project Structure

```
AfterTalk/
├── Apps/
│   ├── AfterTalk/           # Main SwiftUI app
│   ├── AfterTalkCLI/        # CLI tool (aft)
│   ├── AfterTalkFS/         # FSKit extension
│   ├── AfterTalkGUI/        # Classic Mac OS 9 Platinum Finder/Chooser GUI
│   └── AfterTalkHelper/     # XPC helper daemon
├── Libraries/
│   ├── AFPProtocol/         # AFP 2.x implementation
│   ├── AppleTalkCore/       # EtherTalk/ATP/ASP/DDP
│   ├── SMBServer/           # SMB2/3 server
│   ├── WebDAVServer/        # WebDAV server
│   ├── Shared/              # Common networking types
│   └── Utilities/           # MacRoman, AppleDouble, etc.
├── AfterTalkDriver/         # Classic Mac OS driver (68K/PPC)
├── Tests/                   # Unit & integration tests
└── Documentation/           # Protocol specs
```

## AfterTalkDriver (Classic Mac OS)

A System 7-9 driver enabling AppleTalk-over-UDP communication:

- **CFM Application** - Open Transport UDP networking
- **ATLK/DRVR Driver** - LAP Manager integration

Build with CodeWarrior on Classic Mac. Use `make-transfer-disk.sh` to create HFS disk images for file transfer.

## Testing

```bash
swift test                                    # Unit tests
AFP_TEST_HOST=192.168.1.100 swift test        # Integration tests
```

## Contributing

Contributions are welcome. Please consult the protocol documentation in `Documentation/` before implementing new features.

## Acknowledgments

- Apple's [Inside AppleTalk](https://developer.apple.com/library/archive/documentation/mac/pdf/Networking/AppleTalk_Filing_Protocol.pdf) documentation
- The [Netatalk](https://netatalk.io/) project
- The Mac emulation community

## License

MIT License
