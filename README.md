# AfterTalk

A toolkit for connecting modern systems to vintage Macs running Classic Mac OS (System 7, 8, or 9) via AFP, AppleTalk, and PAP protocols.

![AfterTalk Platinum Finder, Chooser with AppleTalk Zones, Floating Toolbar, and Get Info browsing the same volume shown in Mac OS 8.1 under QEMU](docs/screenshots/aftertalk-action.png)

## Overview

AfterTalk provides a complete AFP (Apple Filing Protocol), AppleTalk, and PAP (Printer Access Protocol) implementation in pure Swift, supporting both client and server functionality. It fills the gap left when Apple removed legacy AFP and AppleTalk support from macOS, enabling modern macOS and Linux systems to communicate with Classic Mac file servers, routers, zones, and PostScript LaserWriters.

**Key Capabilities:**

- **Classic Mac OS 9 Platinum GUI (`AfterTalkGUI`)** - Multi-server, multi-volume spatial Finder, Chooser (AppleShare, LaserWriter, Devices, AppleTalk Zones, Bonjour), Get Info, ResEdit-style Resource Browser, and Settings (AppleTalk, Finder, AppleShare, Printing, Appearance) rendered with authentic Mac OS 9 Platinum WDEF/CDEF controls
- **Modern & Vintage Transports** - TCP/IP (DSI, port 548), native EtherTalk (BPF / `AF_PACKET`), zero-privilege LocalTalk over UDP (**LToUDP**, `239.192.76.84:1954`), and **AURP** (RFC 1504 over UDP port 387 for Apple Internet Router, `jrouter`, and GlobalTalk)
- **AppleTalk Zones & Routing** - Full Phase 2 RTMP, ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`), and NBP `BrRq` routed zone browsing across multi-zone AppleTalk internets
- **AFP Client & Server** - Browse and share folders over EtherTalk/ASP, LToUDP/ASP, and AFP-over-TCP (DSI, port 548) simultaneously, with Bonjour (`_afpovertcp._tcp`) discovery and advertisement
- **AppleTalk Printing (PAP / LaserWriter)** - Discover LaserWriters, query live status, print PostScript/PDF/text files, or run a Virtual PostScript LaserWriter spooler (PDF, PostScript, or CUPS forwarding) in both `aft print` and Settings → Printing
- **WebAssembly / WASI Embed (`Embed/`)** - Embeddable AppleTalk/AFP station reactor module for browser/WASM runtimes
- **FSKit Extension** - Native Finder volume support (macOS 26+)
- **Linux FUSE 3 (`Libraries/AFPFuse`)** - Pure-Swift `/dev/fuse` mounting via `aft afp mount` and `AfterTalkGUI` (zero `libfuse3-dev` dependency)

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
- **Linux** - Swift 6.2+ (Ubuntu 22.04+); root privileges (or `CAP_NET_RAW`) required for raw EtherTalk (`LToUDP`, `AURP`, and `TCP/DSI` work with zero elevated privileges); SDL3, OpenGL 3.3, and `libpng` for `AfterTalkGUI`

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

## CLI Tool (`aft`)

```
aft [--log-level <level>] <command> [subcommand] [options]
```

### AppleTalk Operations (`aft talk`)

**Discover zones** (via RTMP/ZIP or AURP):
```bash
aft talk zones --interface vmenet0
aft talk zones --ltoudp                      # Zero-privilege LToUDP (239.192.76.84:1954)
aft talk zones --aurp router.example.com     # Remote AIR / jrouter / GlobalTalk peer (UDP 387)
```

**Discover servers** (like the Chooser):
```bash
aft talk discover --interface vmenet0
aft talk discover --interface vmenet0 --zone "Engineering"
aft talk discover --interface vmenet0 --watch  # Live monitoring
aft talk discover --ltoudp
aft talk discover --aurp router.example.com --zone "GlobalTalk"
```

**Resolve address or NBP name** (AARP / NBP lookup):
```bash
aft talk resolve --interface vmenet0 65280.226.254
aft talk resolve --interface vmenet0 Mac9
```

### AppleTalk Printing (`aft print`)

Discover LaserWriters, query live PAP status, print PostScript/PDF/text files, or host a Virtual PostScript LaserWriter spooler for Classic Macs (supports EtherTalk, `--ltoudp`, and `--aurp`):

```bash
# Discover LaserWriter printers and query live status
aft print list --interface vmenet0
aft print list --ltoudp

# Query status of a specific printer by NBP name or net.node.socket
aft print status --interface vmenet0 "LaserWriter IIg"

# Print a PostScript, PDF, or plain-text file over PAP
aft print send document.pdf --interface vmenet0 --printer "LaserWriter IIg"

# Run a Virtual PostScript LaserWriter (saves PDFs by default, or forwards to CUPS)
aft print serve --interface vmenet0 --name "AfterTalk LaserWriter" --output-dir ~/Desktop/Prints
aft print serve --ltoudp --name "Virtual LaserWriter" --cups-printer My_Printer
```

In `AfterTalkGUI`, LaserWriters appear in **Chooser → LaserWriter** with live status and file printing, and the **Virtual LaserWriter** spooler can be configured in **Settings → Printing**.

### AFP Client (`aft afp connect`)

Supply passwords via `--password-stdin` or the `AFTERTALK_PASSWORD` environment variable (or use `--guest` for guest access).

**Connect via TCP/IP (DSI, port 548):**
```bash
aft afp connect --host 192.168.1.100 --user <username> --password-stdin
```

**Connect via EtherTalk:**
```bash
aft afp connect --transport ethertalk --interface vmenet0 \
  --host 65280.226.254 --user <username> --password-stdin
```

**Connect via LToUDP (zero privileges, Mini vMac / Snow / TashRouter):**
```bash
aft afp connect --ltoudp --host 0.142.250 --user <username> --password-stdin
```

**Connect via AURP (RFC 1504 / GlobalTalk, UDP port 387):**
```bash
aft afp connect --aurp router.example.com --host 200.42.250 --user <username> --password-stdin
```

**Non-interactive mode:**
```bash
AFTERTALK_PASSWORD="<password>" aft afp connect \
  --host 192.168.1.100 --user <username> --command "ls"

AFTERTALK_PASSWORD="<password>" aft afp connect \
  --host 192.168.1.100 --user <username> \
  --command "get RemoteFile.txt /tmp/local.txt"
```

### AFP Server (`aft afp serve`)

Share local directories over native EtherTalk, LToUDP, AFP-over-TCP (DSI, port 548), or **AppleTalk + TCP/IP simultaneously** (`--volume` takes `local_path:VolumeName`):

```bash
# EtherTalk only
aft afp serve --transport ethertalk --interface vmenet0 \
  --name "AfterTalk" --volume /path/to/share:Share

# EtherTalk + TCP/IP (port 548) simultaneously (Classic Macs auto-upgrade to TCP/IP)
aft afp serve --transport ethertalk --interface vmenet0 --tcp \
  --name "AfterTalk" --volume /path/to/share:Share

# TCP/IP (DSI) only (zero elevated privileges, advertises _afpovertcp._tcp via Bonjour on macOS)
aft afp serve --tcp-only --tcp-port 548 \
  --name "AfterTalk" --volume /path/to/share:Share

# Zero-privilege LToUDP (239.192.76.84:1954)
aft afp serve --ltoudp --name "AfterTalk" --volume /path/to/share:Share
```

### Mounting AFP Volumes on Linux (FUSE 3)

Mount an AFP volume directly into the Linux VFS (requires `fuse3` / `fusermount3`, no root required for TCP/IP, LToUDP, or AURP):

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
- Guest access (`No User Authent`)
- Cleartext Password (`Cleartxt Passwrd`)
- Randnum Exchange (`Randnum Exchange`)
- 2-Way Randnum Exchange (`2-Way Randnum exchange`)
- DHCAST128 (`DHCAST128`) & DHX2 (`DHX2`) for AFP 3.x servers (client)

### Transport & Discovery Protocols
- **TCP/DSI** - AFP over TCP/IP (port 548) client & server, with Bonjour (`_afpovertcp._tcp`) discovery and advertisement
- **EtherTalk** - Native AppleTalk Phase 2 over Ethernet via BPF (macOS) / `AF_PACKET` (Linux)
- **LToUDP** - Zero-privilege LocalTalk over UDP multicast (`239.192.76.84:1954`) for Mini vMac, Snow, and TashRouter
- **AURP (RFC 1504)** - AppleTalk over IP exterior-router tunneling (UDP port 387) for Apple Internet Router, `jrouter`, and GlobalTalk
- **AppleTalk Zones** - RTMP, ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`), and NBP `BrRq` / `FwdReq`
- **PAP (Printer Access Protocol)** - LaserWriter client (`OpenConn`, `SendData`, `SendStatus`, PostScript DSC) and Virtual LaserWriter server

### File Operations
- Browse directories across multi-volume, multi-server sessions
- Read/write data and resource forks with progress display
- Create/delete files and folders, rename, move, and copy
- Resource fork and FinderInfo preservation (AppleDouble / extended attributes)
- Desktop database (DTDB) icon & application mapping support

### Protocol Support
- AFP 2.0, 2.1, 2.2 (client & server) and AFP 3.x (client: UTF-8 filenames, `FPLoginExt`, DHX2/DHCAST128)
- MacRoman filename encoding and AppleDouble format

### Not Yet Supported
- AFP 3.x server mode (server currently implements AFP 2.0 / 2.1 / 2.2)
- Kerberos (`Client Krb v2`) authentication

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
│   ├── AfterTalkCLI/        # CLI tool (aft: talk, afp, print)
│   ├── AfterTalkFS/         # FSKit extension
│   ├── AfterTalkGUI/        # Classic Mac OS 9 Platinum Finder/Chooser GUI
│   └── AfterTalkHelper/     # XPC helper daemon
├── Libraries/
│   ├── AFPProtocol/         # AFP 2.x/3.x client, DSI, & AppleTalk ASP transport
│   ├── AFPFuse/             # Pure-Swift Linux FUSE 3 filesystem & /dev/fuse mount driver
│   ├── AFPServer/           # AFP 2.x file server (ASP/EtherTalk, LToUDP, & TCP/DSI)
│   ├── AFPSession/          # High-level AFP session management
│   ├── AfterTalkClient/     # Shared client services (browser tree, transfers, Keychain store)
│   ├── AppleTalkCore/       # EtherTalk/AARP/DDP/RTMP/ZIP/NBP/LToUDP/AURP
│   ├── PAPProtocol/         # AppleTalk Printing (PAP client, virtual LaserWriter server, DSC)
│   ├── Shared/              # Common networking types
│   └── Utilities/           # MacRoman, AppleDouble, resource fork & icon parsers
├── Embed/                   # WebAssembly (WASI) embeddable AppleTalk/AFP station
├── SwiftImGui/              # Declarative Dear ImGui + Mac OS 9 Platinum CDEF/WDEF wrapper
├── Tests/                   # Unit & loopback protocol tests
└── Documentation/           # Protocol specs & Platinum widget comparisons
```

## Testing

```bash
swift test
```

## Contributing

Contributions are welcome. Please consult the protocol documentation in `Documentation/` before implementing new features.

## Acknowledgments

- Apple's [Inside AppleTalk](https://developer.apple.com/library/archive/documentation/mac/pdf/Networking/AppleTalk_Filing_Protocol.pdf) documentation
- The [Netatalk](https://netatalk.io/) project
- The Mac emulation & GlobalTalk communities

## License

MIT License
