# AfterTalk

A toolkit for connecting modern systems to vintage Macs running Classic Mac OS (System 7, 8, or 9) via AFP and AppleTalk protocols.

![AfterTalk Platinum Finder, Chooser with AppleTalk Zones, Floating Toolbar, and Get Info browsing the same volume shown in Mac OS 8.1 under QEMU](docs/screenshots/aftertalk-action.png)

## Overview

AfterTalk provides a complete AFP (Apple Filing Protocol) implementation in pure Swift, supporting both client and server functionality. It fills the gap left when Apple removed legacy AFP support from macOS, enabling modern Macs to communicate with Classic Mac file servers.

**Key Capabilities:**

- **Classic Mac OS 9 Platinum GUI (`AfterTalkGUI`)** - Multi-server, multi-volume spatial Finder, Chooser, Get Info, and ResEdit-style Resource Browser rendered with authentic Mac OS 9 Platinum WDEF/CDEF controls
- **AFP Client** - Connect to Classic Mac file servers via TCP/IP or native EtherTalk
- **AFP Server** - Share directories to Classic Macs via native AppleTalk
- **WebAssembly / WASI Embed (`Embed/`)** - Embeddable AppleTalk/AFP station reactor module for browser/WASM runtimes
- **FSKit Extension** - Native Finder volume support (macOS 26+)
- **Linux FUSE 3 (`Libraries/AFPFuse`)** - Pure-Swift `/dev/fuse` mounting via `aft afp mount` and `AfterTalkGUI` (zero `libfuse3-dev` dependency)
- **Classic Mac Driver** - UDP tunnel driver for System 7-9

## AfterTalkGUI (Classic Mac OS 9 Platinum Finder)

Build and launch the Platinum Finder/Chooser GUI on macOS (Metal) or Linux (SDL3 + OpenGL 3.3):

```bash
swift run AfterTalkGUI
```

On Linux, install SDL3 (`sdl3.pc` via `pkg-config`), OpenGL 3.3, and `libpng-dev`. `Package.swift` automatically enables `AfterTalkGUI` on Linux when `sdl3.pc` is detected (or when `AFTERTALK_ENABLE_LINUX_GUI=1` is set).

![AfterTalkGUI running natively on Linux (XFCE4, SDL3 + OpenGL 3.3) connected over AF_PACKET EtherTalk to Mac OS 8.1 under QEMU](docs/screenshots/aftertalk-linux.png)

## Requirements

- **Swift 6.2+** (uses `swift-binary-parsing` which requires Swift 6.2)
- **macOS 14+** for CLI tool and `AfterTalkGUI`
- **macOS 26 (Tahoe)** for the FSKit extension app
- **Linux** - Swift 6.2+ (Ubuntu 22.04+); root privileges (or `CAP_NET_RAW`) required for EtherTalk; SDL3, OpenGL 3.3, and `libpng` for `AfterTalkGUI`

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

Supply passwords via `--password-stdin` or the `AFTERTALK_PASSWORD` environment variable (or use `--guest` for guest access).

**Connect via TCP/IP (port 548):**
```bash
aft afp connect --host 192.168.1.100 --user <username> --password-stdin
```

**Connect via EtherTalk:**
```bash
# First discover available servers
aft talk discover --interface vmenet0

# Connect using discovered address
aft afp connect --transport ethertalk --interface vmenet0 \
  --host 65280.226.254 --user <username> --password-stdin
```

**Non-interactive mode:**
```bash
AFTERTALK_PASSWORD="<password>" aft afp connect \
  --host 192.168.1.100 --user <username> --command "ls"

AFTERTALK_PASSWORD="<password>" aft afp connect \
  --host 192.168.1.100 --user <username> \
  --command "get RemoteFile.txt /tmp/local.txt"
```

### AFP Server

Share local directories to Classic Macs via native AppleTalk (`--volume` takes `local_path:VolumeName`):

```bash
aft afp serve --transport ethertalk --interface vmenet0 \
  --name "AfterTalk" --volume /path/to/share:Share
```

### Mounting AFP Volumes on Linux (FUSE 3)

Mount an AFP volume directly into the Linux VFS (requires `fuse3` / `fusermount3`, no root required for TCP/IP):

```bash
mkdir -p /tmp/mac-share
aft afp mount /tmp/mac-share --host 192.168.1.100 --user <username> --password-stdin --volume "Macintosh HD"

# Classic Mac resource forks and FinderInfo are exposed as Linux extended attributes:
getfattr -d /tmp/mac-share/SimpleText   # user.com.apple.ResourceFork, user.com.apple.FinderInfo

# Unmount:
fusermount3 -u /tmp/mac-share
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
| `size <path>` | Show file or directory size |
| `df` | Show volume capacity/usage |
| `settype <file> <type> <creator>` | Set Mac file type/creator |
| `detecttype <file>` | Detect type/creator of a remote file |
| `ldetecttype <local-file>` | Detect type/creator of a local file |
| `resdump <file> [type]` | Display resource fork |
| `dtdb` | Inspect Desktop Database entries |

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

The FSKit extension provides native Finder integration (credentials are read from macOS Keychain). See [AGENTS.md](AGENTS.md) for detailed setup instructions.

```bash
# Mount an AFP volume in Finder
mount -F -t aft "aft://<username>@192.168.1.100:548/" /tmp/afpmount
```

## Project Structure

```
AfterTalk/
├── Apps/
│   ├── AfterTalk/           # SwiftUI FSKit host app
│   ├── AfterTalkCLI/        # CLI tool (aft)
│   ├── AfterTalkFS/         # FSKit extension
│   ├── AfterTalkGUI/        # Classic Mac OS 9 Platinum Finder/Chooser GUI
│   └── AfterTalkHelper/     # XPC helper daemon
├── Libraries/
│   ├── AFPProtocol/         # AFP 2.x client & wire protocol
│   ├── AFPFuse/             # Pure-Swift Linux FUSE 3 filesystem & /dev/fuse mount driver
│   ├── AFPServer/           # AFP 2.x file server
│   ├── AFPSession/          # High-level AFP session management
│   ├── AfterTalkClient/     # Shared client services (browser tree, transfers, Keychain store)
│   ├── AppleTalkCore/       # EtherTalk/AARP/DDP/NBP/ATP/ASP
│   ├── Shared/              # Common networking types
│   └── Utilities/           # MacRoman, AppleDouble, resource fork & icon parsers
├── Embed/                   # WebAssembly (WASI) embeddable AppleTalk/AFP station
├── SwiftImGui/              # Declarative Dear ImGui + Mac OS 9 Platinum CDEF/WDEF wrapper
├── AfterTalkDriver/         # Classic Mac OS driver (68K/PPC)
├── Tests/                   # Unit & loopback protocol tests
└── Documentation/           # Protocol specs & Platinum widget comparisons
```

## AfterTalkDriver (Classic Mac OS)

A System 7-9 driver enabling AppleTalk-over-UDP communication:

- **CFM Application** - Open Transport UDP networking
- **ATLK/DRVR Driver** - LAP Manager integration

Build with CodeWarrior on Classic Mac. Use `make-transfer-disk.sh` to create HFS disk images for file transfer.

## Testing

```bash
swift test
```

## Contributing

Contributions are welcome. Please consult the protocol documentation in `Documentation/` before implementing new features.

## Acknowledgments

- Apple's [Inside AppleTalk](https://developer.apple.com/library/archive/documentation/mac/pdf/Networking/AppleTalk_Filing_Protocol.pdf) documentation
- The [Netatalk](https://netatalk.io/) project
- The Mac emulation community

## License

MIT License
