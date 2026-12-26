# AfterTalk

A toolkit for connecting modern systems to vintage Macs running Classic Mac OS (System 7, 8, or 9) via AFP, AppleTalk, and PAP protocols.

![AfterTalk Platinum Finder, Chooser with AppleTalk Zones, Floating Toolbar, and Get Info browsing the same volume shown in Mac OS 8.1 under QEMU](docs/screenshots/aftertalk-action.png)

## Overview

AfterTalk provides a complete AFP (Apple Filing Protocol), AppleTalk, and PAP (Printer Access Protocol) implementation in pure Swift, supporting both client and server functionality. It fills the gap left when Apple removed legacy AFP and AppleTalk support from macOS, enabling modern macOS and Linux systems to communicate with Classic Mac file servers, routers, zones, and PostScript LaserWriters.

**Key Capabilities:**

- **Classic Mac OS 9 Platinum GUI (`AfterTalkGUI`)** - Native multi-window spatial Finder, Chooser (AppleShare, LaserWriter, Devices, AppleTalk Zones, Bonjour, SLP), dedicated **Printers**, **NetBoot Activity**, & **Dial-In Activity** monitors, Peers, AppleTalk Router, InterPoll-style **Network Inspector** (Zones & NBP entity browser, live AEP Echo Test, RTMP/ZIP Routing Table, MacIP Leases, Resolve, Ping, and Packet Monitor), Get Info, Connection & Volume Info (with server message history), non-intrusive inline server message & shutdown banners, ResEdit-style Resource Browser (icons, `'snd '` waveform & audio playback, QuickDraw `'PICT'` v1/v2 images, SimpleText `'styl'` styled text), standalone PICT & SimpleText viewers, and Settings (AppleTalk, Finder on macOS / FUSE Mounts on Linux, AppleShare, Printing, MacIP, Time Server, Proxy, NetBoot, Dial-In, Appearance with **System / Light / Dark Platinum** modes and **System** + 21 Classic Platinum Variations) rendered with authentic Mac OS 9 Platinum WDEF/CDEF controls on macOS (Metal) and Linux (SDL3 + OpenGL 3.3, native Wayland)
- **Serverless P2P Trusted Peers (`Libraries/AppleTalkP2P`, `aft p2p`)** - Zero-backend, end-to-end encrypted AppleTalk over the Internet via Trystero/Nostr signaling and STUN/UDP hole-punching (with optional TURN relay). Includes persistent Ed25519/X25519 identities (`aft1...` Peer Codes, single-use 7-day invite links, full public key fingerprint verification), live Directory (`Unlisted` / `Discoverable` / `Public`), automatic network-range collision remapping (`40000–64999`), per-peer permissions, and per-folder `P2P Access` & `Peer Overrides` in AppleShare
- **Built-in Phase 2 AppleTalk Internet Router (`Libraries/AppleTalkRouter`, `aft router`)** - Seed, Soft-Seed, and Non-Seed routing bridging EtherTalk, LocalTalk over UDP (LToUDP), **TashTalk** USB LocalTalk, **ARAP Dial-In**, AURP (RFC 1504), and dynamic Peer-to-Peer ports into one multi-zone AppleTalk internet with live RTMP routes, ZIP zones, and default-off peer transit isolation
- **ARAP Dial-In / Serial Server (`Libraries/ARAPServer`, `aft talk arap`)** - AppleTalk Remote Access Protocol (ARAP 1.0/2.0) server with MNP4 async framing (ITU-T V.42 Annex A `SYN DLE STX` / `DLE ETX` + CRC-16-IBM), mutual DES challenge-response & guest authentication, regex-free Hayes AT modem emulator/answerer, direct USB-to-serial (`/dev/cu.*`, `/dev/ttyUSB*`), and TCP dial-in (WiModem232 / emulator serial-over-TCP) routed directly into `AppleTalkRouter`
- **MacIP Gateway (`Libraries/MacIPGateway`, `aft macip`)** - IP-over-AppleTalk (`IPGATEWAY`, DDP type 22) with userspace TCP/UDP/ICMP NAT giving Classic Macs (MacTCP / Open Transport) modern Internet access over AppleTalk
- **Classic Mac NetBoot Server (`Libraries/NetBootServer`, `aft netboot`)** - Boot New World ROM PowerPC Macs (iMac G3, B&W G3, Power Mac G4, iBook, PowerBook G3/G4) diskless over Ethernet (hold `N` at startup) with a read-only RFC 1350 + RFC 2347/2348/2349 TFTP server (`Mac OS ROM`), safe ProxyDHCP Apple BSDP responder (`AAPLBSDPC`, `yiaddr = 0.0.0.0` so your LAN DHCP server is never disrupted), optional strictly-filtered NetBoot 1.0 BOOTP (`macnc`, off by default), and integrated `AFPServer` over TCP/DSI serving shared read-only system `.img` and per-client writable shadow `.img` files
- **Live AppleTalk Packet Inspector (`aft talk sniff`, `AppleTalk Tools → Packet Monitor`)** - Real-time protocol dissector (AARP, DDP, RTMP, ZIP, NBP, ATP, ASP, AFP, PAP, AEP, ADSP) with filtering and side-by-side hex/ASCII dump across EtherTalk, LToUDP, TashTalk, and AURP
- **Modern & Vintage Transports** - TCP/IP (DSI, port 548), native EtherTalk (BPF / `AF_PACKET`), zero-privilege LocalTalk over UDP (**LToUDP**, `239.192.76.84:1954`), native **TashTalk USB LocalTalk** (1 Mbps UART + RTS/CTS hardware flow control directly over USB serial with no `tashtalkd` required), and **AURP** (RFC 1504 over UDP port 387 for Apple Internet Router, `jrouter`, and GlobalTalk)
- **AppleTalk Zones & Routing** - Full Phase 2 RTMP, ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`), and NBP `BrRq` routed zone browsing across multi-zone AppleTalk internets
- **AFP Client & Server** - Browse and share folders over EtherTalk/ASP, LToUDP/ASP, AFP-over-TCP (DSI, port 548), and P2P Trusted Peers simultaneously, with Bonjour (`_afpovertcp._tcp`) and SLPv1/SLPv2 (UDP 427, RFC 2165/2608 for Mac OS 8.5–9 Network Browser) discovery/advertisement, per-folder P2P access controls, and client-side `FPGetSrvrMsg` / ASP & DSI Attention server messages and shutdown warnings
- **AppleTalk Printing (PAP & RFC 1179 LPR)** - Discover and print to classic AppleTalk printers (**LaserWriter**, **ImageWriter II**, **ImageWriter LQ**, **HP DeskWriter**, and **Color StyleWriter / GrayShare**), or host multiple simultaneous virtual AppleTalk printers on distinct ATP/PAP sockets (with pure-Swift PNG & multi-page PDF rendering, 4-color CMYK ribbon & PCL3 color support, optional classic green-bar tractor-feed paper styling, raw spool capture, or CUPS forwarding) in both `aft print` and Settings → Printing
- **Program Linking / PPC Toolbox (`Libraries/PPCToolbox`, `aft ppc`, `Program Linking`)** - Remote Apple Events over AppleTalk ADSP (`PPCToolBox` NBP discovery, `IPCListPorts`, `PPCStart` with Guest and Users & Groups DES authentication, `PPCWrite`/`PPCRead`/`PPCEnd`) and Mac OS 9 `eppc://` (TCP port 3031 with COBS-ZPE framing and PBKDF2-DES/HMAC-SHA1). Includes pure-Swift WASI-safe `AEDesc` / `'aevt'` binary wire codecs, live `GetAETE` (`'ascr'`/`'gdte'`) scripting dictionary inspection, built-in Finder/Required remote actions (`restart`, `shutdown`, `sleep`, `empty-trash`, `open`, `quit`), and a Platinum **Program Linking** window in `AfterTalkGUI`
- **WebAssembly / WASI Embed & Browser P2P Client (`Embed/`)** - Embeddable AppleTalk/AFP station reactor module (`AfterTalkEmbed.wasm`) plus a zero-backend static browser P2P client (`Embed/web/`) pairing `trystero/nostr` with WASM
- **Classic Mac Archives & HFS Disk Images (`Libraries/ClassicMacArchives`)** - Pure-Swift, cross-platform (macOS, Linux, WASI) codecs for **MacBinary I/II/III** (`.bin`), **BinHex 4.0** (`.hqx`), **StuffIt Classic & StuffIt 5** (`.sit`, Methods 0, 1, 2, 3, 13, 15/Arsenic), and read-only **Classic HFS / Disk Copy 4.2 / Apple Partition Map** disk images (`.dsk`, `.img`, `.smi`). Integrated into Platinum Finder with auto-decode on drag/upload, context-menu decode/extract/export actions, and a read-only Platinum HFS Disk Image browser window preserving resource forks and HFS Type/Creator metadata
- **FSKit Extension** - Native Finder volume support (macOS 26+)
- **Linux FUSE 3 (`Libraries/AFPFuse`)** - Pure-Swift `/dev/fuse` mounting via `aft afp mount` and `AfterTalkGUI` (zero `libfuse3-dev` dependency) with automatic single-flight session reconnection, volume/fork recovery, and native Linux **Settings → FUSE Mounts** status and mount management

## AfterTalkGUI (Classic Mac OS 9 Platinum Finder)

Build and launch the native multi-window Platinum Finder/Chooser GUI on macOS (Metal) or Linux (SDL3 + OpenGL 3.3, native Wayland & X11):

```bash
swift run AfterTalkGUI
```

On Linux, install SDL3 (`sdl3.pc` via `pkg-config`), OpenGL 3.3, and `libpng-dev`. `Package.swift` automatically enables `AfterTalkGUI` on Linux when `sdl3.pc` is detected (or when `AFTERTALK_ENABLE_LINUX_GUI=1` is set). Under native Wayland (`SDL_VIDEODRIVER=wayland`), each AfterTalk window is an independent `xdg_shell` toplevel with overflowing `xdg_popup` menus and automatic floating hints for fixed-size toolbars and dialogs on tiling compositors (Sway, Hyprland, Omarchy).

When connected to an AFP server, login greetings, live server broadcast messages, and shutdown countdown warnings appear as dismissible inline Platinum CDEF 21 placards directly below the Finder window status bar (never as focus-stealing modal popups), with native OS notifications (`UNUserNotificationCenter` on macOS, `notify-send` on Linux) when `AfterTalkGUI` is in the background. Open **Connection & Volume Info** via **File → Connection Info…**, `⌘I` with no item selected in a Finder window, or right-clicking empty space → **Connection & Volume Info…** to view server details, active shutdown status, and the full recorded message history (including dismissed messages).

![AfterTalkGUI running natively on Linux (XFCE4, SDL3 + OpenGL 3.3) connected over AF_PACKET EtherTalk to Mac OS 8.1 under QEMU](docs/screenshots/aftertalk-linux.png)

## Requirements

- **Swift 6.2+** (uses `swift-binary-parsing` which requires Swift 6.2)
- **macOS 14+** for CLI tool and `AfterTalkGUI`
- **macOS 26 (Tahoe)** for the FSKit extension app
- **Linux** - Swift 6.2+ (Ubuntu 22.04+, Arch Linux / Omarchy on `x86_64` & `aarch64`); root privileges or `setcap cap_net_raw,cap_net_admin=eip` required for raw EtherTalk (`LToUDP`, `AURP`, and `TCP/DSI` work with zero elevated privileges); SDL3, OpenGL 3.3, `libpng`, and `fuse3` for `AfterTalkGUI`

## Installation

### Prebuilt Downloads (GitHub Releases)

Tagged releases (`v*`) publish prebuilt, checksummed artifacts on the [GitHub Releases](https://github.com/codebutler/AfterTalk/releases) page via [`.github/workflows/release.yml`](.github/workflows/release.yml):

| Platform | Artifact | Notes |
| --- | --- | --- |
| **macOS** | `AfterTalk-<version>-macOS.dmg` | Developer ID signed, hardened runtime, Apple notarized & stapled (required for `AfterTalkFS.appex` FSKit extension). Includes `AfterTalk.app` (`AfterTalkFS.appex`, `AfterTalkHelper`, and bundled `aft` CLI at `AfterTalk.app/Contents/MacOS/aft`). |
| **Debian / Ubuntu** (`amd64`, `arm64`) | `aftertalk_<version>_<amd64\|arm64>.deb` | Installs `aft`, `AfterTalkGUI`, resources, desktop entry, icons, `fuse3` & SDL3 dependencies, and grants rootless EtherTalk capabilities (`setcap cap_net_raw,cap_net_admin=eip`) in `postinst`. |
| **Linux Tarball / Arch** (`x86_64`, `aarch64`) | `AfterTalk-<version>-linux-<arch>.tar.gz` | Prebuilt binaries, resources, desktop entry, and hicolor icons; consumed directly by `packaging/arch/PKGBUILD-bin` (`aftertalk-bin`). |
| **WebAssembly** | `AfterTalkEmbed-<version>.wasm` | Optimized (`wasm-opt -Oz`) WASI station reactor module verified against all station proofs. |
| **Checksums** | `SHA256SUMS.txt` | Verify with `sha256sum -c SHA256SUMS.txt --ignore-missing` (or `shasum -a 256 -c`). |

**Local packaging & release signing secrets:**
- Local packaging scripts: `scripts/package-macos.sh` (supports `--unsigned`, `--dry-run`, `--arch arm64|x86_64|universal`), `scripts/package-linux.sh` (`.tar.gz`, `.deb`, and optional `.AppImage` when `appimagetool` is installed), and `scripts/package-wasm.sh`.
- Validate packaging scripts, `.deb` metadata, workflow YAML, and `PKGBUILD-bin` alignment with `./scripts/validate-release-packaging.sh`.
- Automated macOS Developer ID signing and notarization in `.github/workflows/release.yml` uses the following GitHub Actions repository secrets (gracefully skipped on `workflow_dispatch` dry-runs when unset):
  - `MACOS_CERT_P12` (base64-encoded Developer ID Application `.p12` certificate) and `MACOS_CERT_PASSWORD`
  - `APPLE_NOTARY_KEY_P8` (App Store Connect API `.p8` key, raw PEM or base64), `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`, and `APPLE_TEAM_ID` (default `ZJ9GEQ36AH`)

### Arch Linux & Omarchy (`x86_64` / `aarch64`)

Ready-to-build AUR packaging files live in [`packaging/arch/`](packaging/arch/) for both source builds (`PKGBUILD` / `aftertalk`) and prebuilt release tarballs (`PKGBUILD-bin` / `aftertalk-bin`) on `x86_64` and `aarch64` (Apple Silicon Asahi/VMs, Raspberry Pi, etc.):

```bash
# Build and install from source (requires Swift 6.2+, sdl3, libgl, libpng, fuse3)
cd packaging/arch
makepkg -si
```

The package installs `/usr/bin/aft`, `/usr/bin/AfterTalkGUI`, `/usr/share/aftertalk/AfterTalk_AfterTalkGUI.resources/`, hicolor PNG app icons (`16x16`–`512x512`), and `/usr/share/applications/aftertalk.desktop` (picked up automatically by Omarchy's Quickshell launcher and standard freedesktop desktops).

**Rootless Native EtherTalk (`setcap`):** `packaging/arch/aftertalk.install` automatically grants Linux network capabilities on `post_install` and `post_upgrade` so native `AF_PACKET` EtherTalk works without `sudo`:

```bash
sudo setcap cap_net_raw,cap_net_admin=eip /usr/bin/aft /usr/bin/AfterTalkGUI
```

**Omarchy Desktop Polish:** FUSE-mounted AFP volumes open directly in Omarchy's default file manager via `xdg-open`, and selecting **System** under **Settings → Appearance → Platinum Variation** automatically reads `~/.config/omarchy/current/theme/` (`colors.toml`, `hyprland.conf`, `waybar.css`, or `alacritty.toml`) — or your desktop `accent-color` on other Linux desktops — and maps the active accent color to a Classic Mac OS 9 Platinum highlight ramp (in both Light and Dark Platinum modes).

### Building from Source

```bash
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift build              # Debug build
swift build -c release   # Release build
```

The CLI binary will be at `.build/debug/aft` (or `.build/release/aft`).

### Xcode Project

`project.yml` is the source of truth for the Xcode project. `AfterTalk.xcodeproj/` is gitignored and not committed to the repository — generate it locally with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) before opening in Xcode or running `xcodebuild`:

```bash
xcodegen generate
open AfterTalk.xcodeproj
```

## CLI Tool (`aft`)

```
aft [--log-level <level>] <command> [subcommand] [options]
```

### AppleTalk Operations (`aft talk`)

**Discover zones** (via RTMP/ZIP, TashTalk, or AURP):
```bash
aft talk zones --interface vmenet0
aft talk zones --ltoudp                                   # Zero-privilege LToUDP (239.192.76.84:1954)
aft talk zones --serial-device /dev/cu.usbserial-FT1234   # Native TashTalk USB LocalTalk (1 Mbps, RTS/CTS)
aft talk zones --aurp router.example.com                  # Remote AIR / jrouter / GlobalTalk peer (UDP 387)
```

**Discover servers & NBP entities** (Chooser / InterPoll-style):
```bash
aft talk discover --interface vmenet0
aft talk discover --interface vmenet0 --zone "Engineering"
aft talk discover --interface vmenet0 --type =               # All NBP entity types across all zones
aft talk discover --interface vmenet0 --all                  # Same: Workstation, PPCToolBox, TimeLord, Timbuktu, LAN games, etc.
aft talk discover --interface vmenet0 --type LaserWriter --all
aft talk discover --interface vmenet0 --watch --timeout 5    # Live monitoring
aft talk discover --ltoudp --all
aft talk discover --serial-device /dev/cu.usbserial-FT1234
aft talk discover --aurp router.example.com --zone "GlobalTalk" --all
aft talk discover --slp                                      # Discover AFP-over-TCP servers via SLP (UDP 427)
```

In `AfterTalkGUI`, open **Network → Network Inspector...** (or the Toolbar Utilities menu) for the Classic Mac OS 9 InterPoll-style browser with per-zone NBP entity filtering/sorting, live AEP Echo latency tests, active `AppleTalkRouter` RTMP/ZIP tables, and active `MacIPGateway` leases.

**Resolve address or NBP name** (AARP / NBP lookup):
```bash
aft talk resolve --interface vmenet0 65280.226.254
aft talk resolve --interface vmenet0 Mac9
```

**Inspect live AppleTalk traffic** (real-time packet sniffer & dissector):
```bash
aft talk sniff --interface vmenet0
aft talk sniff --interface vmenet0 --filter nbp,asp,zip --hex
aft talk sniff --ltoudp --count 50
aft talk sniff --aurp router.example.com
```

**Run an ARAP dial-in / serial server** (MNP4 + ARAP 1.0/2.0 over USB serial, real modem, or WiModem232 TCP):
```bash
# TCP listener on port 2323 (WiModem232 / SheepShaver / Basilisk II / Mini vMac) with Guest access
aft talk arap --tcp-port 2323 --guest --network 500 --zone "Dial-In"

# USB-to-serial null-modem cable at 57,600 bps with DES challenge-response auth + EtherTalk LAN bridge
AFTERTALK_ARAP_PASSWORD="<password>" aft talk arap \
  --serial /dev/cu.usbserial-FT232R --baud 57600 \
  --user powerbook --network 500 --zone "Dial-In" \
  --bridge-port vmenet0:100-105:Engineering

# Real Hayes/V.34 modem answering incoming phone calls (RING -> ATA -> CONNECT)
aft talk arap --serial /dev/ttyUSB0 --baud 57600 --modem-answer --guest
```

In `AfterTalkGUI`, configure serial/TCP dial-in ports, DES user accounts, and virtual network/zone in **Settings → Dial-In**, and monitor live connected dial-in Macs and session logs in the dedicated **Dial-In Activity** window.

### Serverless P2P Trusted Peers (`aft p2p`)

Connect AfterTalk instances and bridged Classic Macs over the Internet without port forwarding or a central server. Uses persistent Ed25519/X25519 identities, Trystero/Nostr signaling, forward-secret UDP hole-punching, and automatic network-range collision remapping:

```bash
# Show your persistent Peer Code (aft1...), URI, and short fingerprint
aft p2p id

# Create a single-use 7-day auto-approve invite link with preset permissions
aft p2p invite --apple-share --printing --bridge

# Send a signed Trust Request to a friend's Peer Code or Invite URI
aft p2p trust aft1... --note "Hey from 68kMLA!"

# Review status, approve pending requests, revoke, or block peers
aft p2p status
aft p2p approve A7F2-91C4 --printing --bridge
aft p2p revoke A7F2-91C4
aft p2p block A7F2-91C4

# Browse live online peers advertising on the public Directory
aft p2p directory

# Run the P2P Trusted Peers daemon
aft p2p run --visibility discoverable --name "Eric's Mac" --zone "Eric's Lab"

# Encrypted passphrase-protected identity backup & restore
aft p2p export --out ~/aftertalk-id.aftkey --passphrase "<passphrase>"
aft p2p import ~/aftertalk-id.aftkey --passphrase "<passphrase>"
```

In `AfterTalkGUI`, open the **Peers** window from the floating toolbar to manage **Trusted** peers, verify full 64-character public key fingerprints on **Requests**, browse **Directory**, generate invite links, and configure per-folder P2P permissions in **Settings → AppleShare**. A zero-backend static web client is also included in `Embed/web/`.

### Model Context Protocol Server (`aft mcp`)

Expose all AfterTalk capabilities — AppleTalk discovery/probing/packet dissection, AFP file sharing, Classic Mac resource/icon/archive/disk-image inspection, AppleTalk & LPR printing, all 10 managed background services, Serverless P2P Trusted Peers, Program Linking (Remote Apple Events), OS mounts, and live `AfterTalkGUI` inspection & control — to AI agents such as Claude Desktop, Cursor, and Claude Code using the official Swift MCP SDK:

```bash
# Auto-attaches to running AfterTalkGUI over an owner-only Unix socket (mcp.sock),
# or seamlessly falls back to standalone headless mode when AfterTalkGUI is not running
aft mcp

# Standalone headless server with optional read-only safety or subset of profiles
aft mcp --standalone --read-only
aft mcp --standalone --profile core,services,remote --default-interface vmenet0

# Streamable HTTP MCP endpoint on localhost (127.0.0.1:8748/mcp)
aft mcp --standalone --transport http --port 8748
```

Claude Desktop / Cursor configuration (`claude_desktop_config.json` or `.cursor/mcp.json`):
```json
{
  "mcpServers": {
    "aftertalk": {
      "command": "aft",
      "args": ["mcp"]
    }
  }
}
```

In `AfterTalkGUI`, configure the built-in MCP bridge and copy the ready-to-paste client config in **Settings → MCP**, and review/approve first-time MCP clients, revoke access, or inspect live tool activity in the dedicated **MCP Activity** window (accessible from the toolbar Utilities menu or **Settings → MCP → Show MCP Activity…**).

### Built-in AppleTalk Router (`aft router`)

Bridge EtherTalk, LocalTalk over UDP (LToUDP), **TashTalk USB LocalTalk**, AURP (RFC 1504), and dynamic Peer-to-Peer ports into one Phase 2 multi-zone AppleTalk internet:

```bash
# Seed EtherTalk (nets 100–105, zones Engineering & QA) + bridge LToUDP (net 200)
aft router start \
  --port vmenet0:100-105:Engineering,QA \
  --port ltoudp:200-200:LocalTalk

# Bridge a real LocalTalk/PhoneNET Mac via TashTalk USB adapter (net 300) to EtherTalk
aft router start \
  --port en0:100-105:Engineering \
  --port tashtalk@/dev/cu.usbserial-FT1234:300:PhoneNET

# Soft-seed or non-seed Ethernet + connect an AURP exterior router peer (UDP 387)
aft router start \
  --port en0:softseed:100-105:Engineering \
  --aurp-peer air.globaltalk.example:387
```

In `AfterTalkGUI`, manage ports, live RTMP routing tables, and ZIP zones in **AppleTalk Router** (from the toolbar Utilities menu or **Settings → AppleTalk**).

### MacIP Gateway (`aft macip`)

Provide IPv4/Internet connectivity to Classic Macs running MacTCP or Open Transport over AppleTalk (`IPGATEWAY`, DDP type 22 + userspace NAT):

```bash
# Start MacIP Gateway on EtherTalk or LocalTalk over UDP
aft macip start --interface vmenet0 --subnet 192.168.199.0/24 --dns 1.1.1.1
aft macip start --interface ltoudp --name "AfterTalk MacIP"
```

In `AfterTalkGUI`, configure the MacIP Gateway in **Settings → MacIP** and monitor active client IP leases in **AppleTalk Tools → MacIP Leases** (via the **Show MacIP Leases…** button).

### AppleTalk Printing (`aft print`)

Discover classic AppleTalk printers (**LaserWriter**, **ImageWriter II**, **ImageWriter LQ**, **HP DeskWriter**, and **Color StyleWriter / GrayShare**), query live PAP status, print PostScript/PDF/images/text to real vintage printers, or host multiple virtual AppleTalk printers simultaneously (supports EtherTalk, `--ltoudp`, `--serial-device` TashTalk, `--aurp`, and RFC 1179 `--lpr`):

```bash
# Discover all classic AppleTalk printers and query live PAP status (filter optionally with --type)
aft print discover --interface vmenet0
aft print list --ltoudp --type imagewriter,deskwriter

# Query status of a specific printer by NBP name (or object:Type) or net.node.socket
aft print status --interface vmenet0 "LaserWriter IIg"
aft print status --ltoudp "ImageWriter II:ImageWriter"

# Print PostScript, PDF, plain text, or raster images to real vintage printers over PAP
aft print send document.pdf --interface vmenet0 --printer "LaserWriter IIg"
aft print send chart.png --ltoudp --printer "Studio ImageWriter" --color
aft print send notes.txt --ltoudp --printer "HP DeskWriter" --type deskwriter

# Run one or more virtual Classic AppleTalk printers simultaneously (PDF, PNG, Raw, or CUPS)
aft print serve --interface vmenet0 --name "AfterTalk" \
  --type laserwriter,imagewriter,lq,deskwriter,stylewriter --green-bar \
  --output-dir ~/Desktop/Prints
aft print serve --ltoudp --type imagewriter --output-format png --green-bar
aft print serve --ltoudp --name "Virtual LaserWriter" --cups-printer My_Printer
```

> **Color StyleWriter / GrayShare scope:** Virtual `Color StyleWriter` / `StyleWriter` / `GrayShare` registers NBP, answers PAP `SendStatus`, renders plain-text and PCL3 streams (e.g. Color StyleWriter Pro) to PDF/PNG, and losslessly captures proprietary Apple PrinterShare/GrayShare QuickDraw spool streams as `.swraw` files.

In `AfterTalkGUI`, discovered AppleTalk printers appear in **Chooser → LaserWriter** with live status and file printing, simultaneous virtual printers (**LaserWriter**, **ImageWriter II**, **ImageWriter LQ**, **HP DeskWriter**, **Color StyleWriter**, and **LPR**) plus the ImageWriter green-bar paper option are configured in **Settings → Printing**, and live virtual printer status & recent print jobs are monitored in the dedicated **Printers** window (accessible from the floating toolbar or **Settings → Printing → Show Printers…**).

### Program Linking / Remote Apple Events (`aft ppc`)

Discover Classic Macs advertising Program Linking (`PPCToolBox`) over AppleTalk ADSP (EtherTalk, `--ltoudp`, `--serial-device`, or `--aurp`) or connect over Mac OS 9 `eppc://` (TCP port 3031), list linkable applications, send Apple Events, run remote Finder actions, and inspect live `'aete'` scripting dictionaries:

```bash
# Discover Classic Mac hosts advertising PPCToolBox via NBP
aft ppc hosts --interface vmenet0
aft ppc hosts --ltoudp

# List running linkable applications on a host (NBP name, net.node.socket, or eppc://)
aft ppc list --interface vmenet0 "Power Mac G4"
aft ppc list eppc://192.168.1.50:3031

# Fetch and decode an application's live scripting dictionary via GetAETE ('ascr'/'gdte')
aft ppc dictionary --interface vmenet0 "Power Mac G4" Finder --user eric --password-stdin

# Run built-in remote actions (restart, shutdown, sleep, empty-trash, quit, open)
aft ppc action --interface vmenet0 "Power Mac G4" empty-trash --user eric --password-stdin
aft ppc action --interface vmenet0 "Power Mac G4" quit --app SimpleText

# Send any raw 4CC Apple Event with optional direct object ('----')
aft ppc send --interface vmenet0 "Power Mac G4" SimpleText aevt oapp
```

In `AfterTalkGUI`, open **Network → Program Linking...** (or the Toolbar Utilities menu) to browse `PPCToolBox` hosts and linkable applications, authenticate with Guest or Users & Groups, trigger remote actions, and browse decoded `GetAETE` scripting dictionaries.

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

**Connect via TashTalk USB LocalTalk (1 Mbps UART + RTS/CTS):**
```bash
aft afp connect --transport tashtalk --serial-device /dev/cu.usbserial-FT1234 \
  --host 0.142.250 --user <username> --password-stdin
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

AFP login greetings, live server broadcast messages, and server shutdown countdown warnings (`FPGetSrvrMsg` and ASP/DSI Attention) are emitted cleanly to `stderr` so `stdout` stays script-safe when piping or running `--command`.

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

# Native TashTalk USB LocalTalk (1 Mbps UART + RTS/CTS)
aft afp serve --transport tashtalk --serial-device /dev/cu.usbserial-FT1234 \
  --name "AfterTalk" --volume /path/to/share:Share
```

### Classic Mac NetBoot Server (`aft netboot`)

Boot New World ROM PowerPC Macs (iMac G3, B&W G3, Power Mac G4, iBook, PowerBook G3/G4) diskless over Ethernet (hold `N` at startup) using ProxyDHCP Apple BSDP (`AAPLBSDPC`), read-only TFTP (`Mac OS ROM`), and AfterTalk's integrated `AFPServer` over TCP/DSI:

```bash
# List discovered .nbi bundles or Mac OS ROM + .img boot sets
aft netboot list --images-dir ~/NetBoot

# Start ProxyDHCP BSDP (UDP 67, yiaddr=0.0.0.0) + TFTP (UDP 69) + AFP-over-TCP (548)
# (Use sudo on macOS/Linux to bind privileged ports 67 and 69)
sudo aft netboot serve --images-dir ~/NetBoot

# Optional: enable strictly-filtered Classic NetBoot 1.0 BOOTP (macnc) for 1999 B&W G3 / early iMac G3
# (disabled by default; strictly ignores non-Apple DHCP/BOOTP traffic)
sudo aft netboot serve --images-dir ~/NetBoot \
  --enable-netboot1 \
  --reservation 00:05:02:8a:14:c2=192.168.1.241 \
  --netboot1-range 192.168.1.240-192.168.1.249 \
  --netboot1-mask 255.255.255.0
```

In `AfterTalkGUI`, open **Settings → NetBoot** (or **Network → NetBoot Settings...**) to select your NetBoot images folder, inspect discovered `.nbi` / `Mac OS ROM` sets, and configure optional NetBoot 1.0 BOOTP reservations, and open **NetBoot Activity** (**Network → NetBoot Activity...** or **Show NetBoot Activity...**) to monitor live BSDP, NetBoot 1.0, TFTP, and AFP boot events.

### Mounting AFP Volumes on Linux (FUSE 3)

Mount an AFP volume directly into the Linux VFS (requires `fuse3` / `fusermount3` and `/dev/fuse`, no root required for TCP/IP, LToUDP, or AURP). `AFPFuse` automatically detects transport/session loss, runs a single-flight reconnect with bounded exponential backoff, reopens the AFP volume, clears stale open forks, and transparently reopens forks on subsequent reads:

```bash
mkdir -p /tmp/mac-share
aft afp mount /tmp/mac-share --host 192.168.1.100 --user <username> --password-stdin --volume "Macintosh HD"

# Optional flags: --read-only, --allow-other, --ltoudp, --aurp <peer[:387]>
# Classic Mac resource forks and FinderInfo are exposed as Linux extended attributes:
getfattr -d /tmp/mac-share/SimpleText   # user.com.apple.ResourceFork, user.com.apple.FinderInfo

# Unmount:
fusermount3 -u /tmp/mac-share
```

In `AfterTalkGUI` on Linux, open **Settings → FUSE Mounts** to inspect `/dev/fuse` and `fusermount3` availability, configure the default mount base directory (default `~/AfterTalk`), and open (`xdg-open`) or unmount active `fuse.aftertalk` mounts.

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
- **TCP/DSI** - AFP over TCP/IP (port 548) client & server, with Bonjour (`_afpovertcp._tcp`) and SLPv1/SLPv2 (UDP 427) discovery and advertisement
- **EtherTalk** - Native AppleTalk Phase 2 over Ethernet via BPF (macOS) / `AF_PACKET` (Linux)
- **LToUDP** - Zero-privilege LocalTalk over UDP multicast (`239.192.76.84:1954`) for Mini vMac, Snow, and TashRouter
- **TashTalk USB LocalTalk** - Native 1 Mbps / 8N1 / RTS-CTS USB serial LocalTalk transport and Phase 1 router port (`AppleTalkCore/TashTalk`, no `tashtalkd` daemon needed) for Ethernet-less Classic Macs over PhoneNET
- **ARAP 1.0 / 2.0 Dial-In (`Libraries/ARAPServer`)** - MNP4 async framing (V.42 Annex A), Hayes AT null-modem emulator & physical modem answerer (`RING` → `ATA`), DES mutual challenge-response & guest auth, and virtual `ARAPRouterPort` bridging dial-in Macs over USB serial or TCP (WiModem232) into `AppleTalkRouter`
- **AURP (RFC 1504)** - AppleTalk over IP exterior-router tunneling (UDP port 387) for Apple Internet Router, `jrouter`, and GlobalTalk (including passive/wildcard LAN AURP peering for BlueSCSI Wi-Fi Macs)
- **Serverless P2P (Trystero/Nostr)** - Mutual-consent encrypted peer-to-peer AppleTalk tunneling over UDP hole-punching / optional TURN relay, with automatic network-number collision remapping (`40000–64999`)
- **AppleTalk Routing & Zones** - Built-in Phase 2 RTMP/ZIP router (Seed, Soft-Seed, Non-Seed), ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`), and NBP `BrRq` / `FwdReq`
- **MacIP (`IPGATEWAY`)** - IP-over-AppleTalk (DDP type 22) gateway with userspace TCP/UDP/ICMP NAT for MacTCP & Open Transport
- **Classic Mac NetBoot (`NetBootServer`)** - Read-only RFC 1350 + RFC 2347/2348/2349 TFTP (`blksize`/`tsize`/`timeout`), safe ProxyDHCP BSDP (`AAPLBSDPC`, `yiaddr = 0.0.0.0`), optional strictly-filtered NetBoot 1.0 BOOTP (`macnc`), `.nbi` discovery (`NBImageInfo.plist`), and per-client writable shadow `.img` provisioning backed by `AFPServer` over TCP/DSI
- **PAP (Printer Access Protocol) & Vintage Printers** - Full PAP client & simultaneous multi-printer virtual server (`LaserWriter` PostScript DSC 2.0, `ImageWriter` 8-pin 72/144 dpi + 4-color CMYK ribbon + green-bar paper, `LQ` 24-pin 216 dpi, `DeskWriter` HP PCL3 modes 0–3 + CMY/KCMY/RGB, `Color StyleWriter` / `GrayShare` capture, pure-Swift PNG & multi-page PDF output, and RFC 1179 LPR)
- **Program Linking (PPC Toolbox & `eppc://`)** - Remote Apple Events over ADSP (`PPCToolBox`, `IPCListPorts`, `PPCStart`/`PPCWrite`/`PPCRead`/`PPCEnd`) and Mac OS 9 `eppc://` TCP port 3031, `AEDesc`/`'aevt'` binary codec, and `GetAETE` (`'aete'`) scripting dictionary decoder
- **Packet Dissector** - Live inspection of AARP, DDP, RTMP, ZIP, NBP, ATP, ASP, AFP, PAP, AEP, and ADSP packets in CLI and GUI

### File Operations
- Browse directories across multi-volume, multi-server sessions
- Read/write data and resource forks with progress display
- Create/delete files and folders, rename, move, and copy
- Resource fork and FinderInfo preservation (AppleDouble / extended attributes)
- Classic Mac archive & disk image workflows: auto-decode `.bin`/`.hqx` on upload, extract `.sit` archives, export any AFP file as MacBinary III (`.bin`), and browse `.dsk`/`.img`/`.smi` HFS disk images directly in Platinum Finder
- Desktop database (DTDB) icon & application mapping support

### Protocol Support
- AFP 2.0, 2.1, 2.2 (client & server) and AFP 3.x (client: UTF-8 filenames, `FPLoginExt`, DHX2/DHCAST128)
- AFP server messages (`FPGetSrvrMsg`, MacRoman & AFP 3.0+ UTF-8) and asynchronous ASP/DSI Attention notifications (login greetings, live server broadcasts, shutdown countdowns, cancellations, and disconnect/crash notices)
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
│   ├── AfterTalkCLI/        # CLI tool (aft: talk, afp, print, ppc, macip, time, netboot, router, p2p, proxy, mcp)
│   ├── AfterTalkFS/         # FSKit extension
│   ├── AfterTalkGUI/        # Classic Mac OS 9 Platinum Finder/Chooser GUI
│   └── AfterTalkHelper/     # XPC helper daemon
├── Libraries/
│   ├── AFPProtocol/         # AFP 2.x/3.x client, DSI, & AppleTalk ASP transport
│   ├── AFPFuse/             # Pure-Swift Linux FUSE 3 filesystem & /dev/fuse mount driver
│   ├── AFPServer/           # AFP 2.x file server (ASP/EtherTalk, LToUDP, TCP/DSI, & P2P ACLs)
│   ├── AFPSession/          # High-level AFP session management
│   ├── AfterTalkClient/     # Shared client services (browser tree, transfers, AFP probing, Keychain store)
│   ├── AfterTalkMCP/        # Official Swift MCP SDK server, Unix socket GUI bridge, Streamable HTTP & approval store
│   ├── AppleTalkCore/       # EtherTalk/AARP/DDP/RTMP/ZIP/NBP/LToUDP/AURP & packet dissector
│   ├── AppleTalkP2P/        # Serverless P2P Trusted Peers (Trystero/Nostr, hole-punching, remapper)
│   ├── AppleTalkRouter/     # Built-in Phase 2 AppleTalk Internet Router (EtherTalk, LToUDP, AURP, P2P)
│   ├── ARAPServer/          # ARAP 1.0/2.0 dial-in server (MNP4 async framing, DES auth, AT modem, RouterPort)
│   ├── ClassicMacArchives/  # MacBinary I/II/III, BinHex 4.0, StuffIt Classic/5, & HFS/DC42/APM disk images
│   ├── MacIPGateway/        # MacIP IP-over-AppleTalk gateway (DDP type 22 + userspace NAT)
│   ├── NetBootServer/       # Classic Mac NetBoot (TFTP + BSDP ProxyDHCP + NetBoot 1.0 BOOTP + AFP shadows)
│   ├── PAPProtocol/         # AppleTalk PAP (LaserWriter, ImageWriter II/LQ, DeskWriter PCL3, StyleWriter) & LPR
│   ├── PPCToolbox/          # Program Linking / PPC Toolbox client (ADSP & eppc://), AEDesc & 'aete' codecs
│   ├── Shared/              # Common networking types
│   └── Utilities/           # MacRoman, AppleDouble, resource fork, icon, snd, PICT & styl decoders
├── Embed/                   # WebAssembly (WASI) embeddable station & static browser P2P client (web/)
├── packaging/arch/          # Arch Linux / Omarchy PKGBUILD, PKGBUILD-bin, .desktop, setcap install, hicolor icons
├── scripts/                 # Release packaging (package-macos/linux/wasm.sh), validation, Wayland & screenshot scripts
├── SwiftImGui/              # Declarative Dear ImGui + Mac OS 9 Platinum CDEF/WDEF & native multi-window
├── Tests/                   # Unit, loopback, & live P2P protocol tests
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
