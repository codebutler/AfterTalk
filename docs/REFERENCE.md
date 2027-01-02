# AfterTalk Technical, CLI & Protocol Reference

[Start here](../README.md) ·
[Test Matrix](test-matrix/) ·
[Reverse Engineering Index](reverse-engineering/INDEX.md) ·
[VM Lab Setup](testing/VM_LAB_SETUP.md) ·
[Classic Mac apps](testing/CLASSIC_MAC_APPS.md) ·
[Agent Rules](../AGENTS.md)

Complete technical, CLI, packaging, protocol, and repository reference for connecting modern systems to vintage Macs running Classic Mac OS (System 7, 8, or 9) via AFP, AppleTalk, PAP, ANA/ARD, PPC Toolbox, MacIP, ARAP, NetBoot, TimeLord/SNTP, and Retro Proxy.

## Contents

- [Overview](#overview)
- [AfterTalk Desktop App (Classic Mac OS 9 Platinum Finder)](#aftertalk-desktop-app-classic-mac-os-9-platinum-finder)
- [Requirements](#requirements)
- [Installation & Packaging](#installation--packaging)
  - [Prebuilt Downloads (GitHub Releases)](#prebuilt-downloads-github-releases)
  - [Raspberry Pi (64-bit aarch64)](#raspberry-pi-64-bit-aarch64-pi-3-4-5-zero-2-w)
  - [Arch Linux & Omarchy](#arch-linux--omarchy-x86_64--aarch64)
  - [Building from Source & Xcode Project](#building-from-source)
- [CLI Tool (`aft`)](#cli-tool-aft)
  - [AppleTalk Operations (`aft talk`)](#appletalk-operations-aft-talk)
  - [Serverless P2P Trusted Peers (`aft p2p`)](#serverless-p2p-trusted-peers-aft-p2p)
  - [Model Context Protocol Server (`aft mcp`)](#model-context-protocol-server-aft-mcp)
  - [Built-in AppleTalk Router (`aft router`)](#built-in-appletalk-router-aft-router)
  - [Apple Network Assistant (`aft ana`)](#apple-network-assistant-aft-ana)
  - [Timbuktu Pro Remote Control (`aft timbuktu`)](#timbuktu-pro-remote-control-aft-timbuktu)
  - [MacIP Gateway (`aft macip`)](#macip-gateway-aft-macip)
  - [Retro HTTP Proxy & TLS Bridge (`aft proxy`)](#retro-http-proxy--tls-bridge-aft-proxy)
  - [Time Server (`aft time`)](#time-server-aft-time)
  - [Chat Rooms (`aft chat`)](#chat-rooms-aft-chat)
  - [AppleTalk Printing (`aft print`)](#appletalk-printing-aft-print)
  - [Program Linking / Remote Apple Events (`aft ppc`)](#program-linking--remote-apple-events-aft-ppc)
  - [AFP Client (`aft afp connect`)](#afp-client-aft-afp-connect)
  - [AFP Server (`aft afp serve`)](#afp-server-aft-afp-serve)
  - [Scheduled Incremental AFP Backups (`aft afp backup`)](#scheduled-incremental-afp-backups-aft-afp-backup)
  - [Classic Mac NetBoot Server (`aft netboot`)](#classic-mac-netboot-server-aft-netboot)
  - [Classic Mac Archives, Disk Images & Resources (`aft mac`)](#classic-mac-archives-disk-images--resources-aft-mac)
  - [Headless Daemon & Remote Management (`aft daemon`)](#headless-daemon--remote-management-aft-daemon)
  - [Software Updates (`aft update`)](#software-updates-aft-update)
  - [Mounting AFP Volumes on Linux (FUSE 3)](#mounting-afp-volumes-on-linux-fuse-3)
  - [Interactive REPL Commands](#interactive-repl-commands)
- [Channel-Aware Auto-Updates & Release Automation](#channel-aware-auto-updates--release-automation)
- [Supported Features](#supported-features)
- [FSKit Extension (macOS 26+)](#fskit-extension-macos-26)
- [Project Structure](#project-structure)
- [Testing & Classic Mac QEMU Lab](#testing)
- [Telemetry & Privacy](#telemetry--privacy)
- [Contributing, Acknowledgments & License](#contributing)

## Overview

AfterTalk provides a complete AFP (Apple Filing Protocol), AppleTalk, and PAP (Printer Access Protocol) implementation in pure Swift, supporting both client and server functionality. It fills the gap left when Apple removed legacy AFP and AppleTalk support from macOS, enabling modern macOS and Linux systems to communicate with Classic Mac file servers, routers, zones, and PostScript LaserWriters.

**Key Capabilities:**

- **Classic Mac OS 9 Platinum GUI** - Native multi-window spatial Finder, Mac OS 9–style **First-Time Setup Assistant** (preconfigured with sensible defaults for AppleShare `~/Public`, all 5 virtual AppleTalk printers, Retro Web Proxy, Discoverable P2P, and MCP Server, with persistent auto-start for running services), live interactive **Network Map** (persisted **Top-Down** & **Left-to-Right** orthogonal tree topology across EtherTalk, LocalTalk/TashTalk/LToUDP, TCP/IP, MacIP IPv4 leases, P2P WebRTC peers, RTMP/AURP routers, and ARAP Dial-In clients, with RTMP routers below the network they are attached to, three or more AURP tunnels in one item that opens by zone and can be renamed, and hardware-specific 32×32 Classic Mac Platinum silhouettes — Compact Mac, LC Pizza Box, Desktop Mac, Beige Tower, All-in-One Performa, PowerBook, iMac G3, iBook, G3/G4/G5 Tower, Mac mini G4, Apple IIgs, LaserWriter, ImageWriter, and StyleWriter/DeskWriter — auto-detected from Bonjour `_device-info._tcp` `model=...`, Apple `Gestalt('mach')`, classic model/hostname heuristics, and NBP/PAP `product` queries with OS-era fallback and a clickable per-host **Choose Icon** picker in Get Info, frameless clickable service icons (including active AppleTalk LAN game lobbies for Marathon, Bolo, Spectre Supreme, NetTrek, MazeWars+, Warcraft II, Myth, and Strategic Conquest with joystick icons on the map and live AEP RTT/jitter & lockstep stall caution in Get Info, backed by automatic always-on low-latency game DDP prioritization with anti-starvation on P2P egress) with instant tooltips, 7×7 pixel-circle transceiver LEDs (directional green TX / amber RX, 0% idle CPU when quiet) & 6×6 packet pulses (both Hub ↔ Node and direct `Node A → Node B` peer/routed flows across EtherTalk, `wasm0`, LToUDP, and AppleTalk Router), capability-aware right-click context menu & Get Info inspector modal with bidirectional clipboard pull/push and ADB keystroke typing, OS-level and in-app drag-and-drop directly onto Network Map nodes (upload/copy to AFP Macs, Copy Items via ANA, print to PAP printers, open disk images / inspect classic archives / share into local AppleShare on the AfterTalk Hub, and inter-window dragging from AFP File Browser and Disk Image Browser windows with live Platinum focus halo and 1-line beveled placard feedback across macOS, Linux SDL3, and WebAssembly), unified 48×42 icon-only top toolbar (`Connect…`, `Mounts`, `Utilities`, 1:1 service buttons, and top-right icon-only `Map | Chooser` segmented bevel toggle), frameless edge-to-edge canvas, and `Cmd+1` / `Cmd+2` / `Cmd+K` shortcuts), resizable **Chooser** (AppleShare, **Printers**, unified **Remote Control** combining ANA/ARD + **Timbuktu Pro** + Program Linking, hardware-specific Mac & printer icons, automatic AppleTalk Zones when 2+ zones exist, Bonjour, SLP, plus live Observe/Control Remote Screen windows, FlashNotes, inventory, messages, and Screen Curtain), dedicated **AppleShare Activity**, **Printing Activity**, **Proxy Activity**, **NetBoot Activity**, **Dial-In Activity**, **Peers Activity**, **Router Activity**, & **MCP Activity** monitors, InterPoll-style **Network Inspector** (Zones & NBP entity browser, live AEP Echo Test, RTMP/ZIP Routing Table, MacIP Leases, Resolve, Ping, and Packet Monitor), Get Info, Connection & Volume Info (with server message history), non-intrusive inline server message & shutdown banners, ResEdit-style Resource Browser (icons, `'snd '` waveform & audio playback, QuickDraw `'PICT'` v1/v2 images, SimpleText `'styl'` styled text), Finder-style **Spacebar Quick Look** (live selection-following previews for QuickDraw PICT, **MacPaint `'PNTG'`** 576×720 PackBits bitmaps with Fit/100% zoom & PNG export, **HyperCard 1.x/2.x `'STAK'`** stacks with WOBA bitmaps, interactive card-by-card navigation, field/button overlays, read-only HyperTalk script inspector, & PNG/script export, standard raster images, SimpleText `'styl'`, plain text, System 7 Sound / `'snd '` waveform & playback, archive/disk-image summary cards with **Open in Browser**, and Classic Mac fallback info cards across File Browser and Disk Image Browser), and Settings (Network, Finder on macOS / Mounted Volumes on Linux, Application with Login Item startup and Appearance **System / Light / Dark Platinum** modes + **System** & 21 Classic Platinum Variations, AppleShare, Printing, MacIP, Time Server, Proxy, NetBoot, Dial-In, Peers, Router, and MCP) rendered with authentic Mac OS 9 Platinum WDEF/CDEF controls on macOS (Metal) and Linux (SDL3 + OpenGL 3.3, native Wayland)
- **Apple Network Assistant (`Sources/AppleNetworkAssistant`, `aft ana`)** - Authentic Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2) `NetCommander` client over **AppleTalk DDP** (static socket `0x27`, DDP protocol type `0xAF`, NBP `"MLS 2.0"`) and **IPv4 UDP port `3283`**: unauthenticated discovery (`0x15`→`0x06`) & 226 B status polling (`0x14`→`0x01`), 4-tier `0x7D01`→`0x7D00` auth (Classic `Hash32`+`"Mike"`, ANA 3.x `Hash32`, ARD 1.2 `"DHEX"` 512-bit DH + MD5 + AES-128-ECB, ARD 1.0 `crypt`+SHA-1), inventory (`0x16`), messages (`0x1E`), Screen Curtain (`0x1F`), open apps (`0x42`), Empty Trash (`0x26`), logout (`0x41`), power (`0x3D`), Wake-on-LAN (`0x1388`), 32×32 adaptive-palette RGB555 tile streaming (`0x03`) with 4,001-slot tile cache, Classic CLUT/rects, 32-packet selective-repeat ARQ (`0x05`), and unified `0x20` mouse/keyboard input (40 B cleartext / 48 B AES-128-ECB)
- **Timbuktu Pro Remote Control (`Sources/TimbuktuProtocol`, `aft timbuktu`)** - Clean-room Farallon / Netopia Timbuktu Pro (v3.x–5.x, compatible with 68k System 7.5.5 / 7.6.1 and PowerPC Mac OS 8/9) client over **AppleTalk ATP + ADSP** (NBP `"Timbuktu Host"` / `"Timbuktu Host Windows"`) and **TCP/IP** (UDP port `407` + dynamic TCP streams): `0x0023` host info query, Guest, Legacy Scrambled & Registered User Double-Pass FIPS 46-3 DES challenge-response authentication (`0x0020`), live **Observe** QuickDraw Protocol (QDP) framebuffer decoder (1/2/4/8/16/32 bpp, `PUP_SmallCache`/`PUP_BigCache`, `PixPat` tiling, `RegionData` XOR scanlines), interactive **Control** mouse & ADB keyboard injection, and Service 2 **FlashNotes** with Mac file attachments (`'T$2a'`)
- **Serverless P2P Trusted Peers (`Sources/AppleTalkP2P`, `aft p2p`)** - Zero-backend, end-to-end encrypted AppleTalk over the Internet via Trystero/Nostr signaling and standard WebRTC DataChannels (`libdatachannel` native + browser `RTCPeerConnection` interoperability, with STUN/TURN support). Includes persistent hybrid post-quantum identities (ML-DSA-65 + Ed25519 signatures, ML-KEM-768 + X25519 key exchange, own AES-256-GCM encryption of all traffic; `aft1...` Peer Codes, single-use 7-day invite links, full public key fingerprint verification), live Directory (`Unlisted` / `Discoverable` / `Public`), automatic safe `.softSeed` local AppleTalk LAN bridging for bridged peers, automatic network-range collision remapping (`40000–64999`), always-on low-latency game DDP prioritization, per-peer permissions, and per-folder `P2P Access` & `Peer Overrides` in AppleShare
- **Built-in AppleTalk Phase 1 ↔ Phase 2 Transition Router (`Sources/AppleTalkRouter`, `aft router`)** - Seed, Soft-Seed, and Non-Seed routing bridging EtherTalk (Phase 2 802.3 LLC/SNAP + optional Phase 1 Ethernet II `0x809B` DDP / `0x80F3` AARP), zero-root **UDP Ethernet (QEMU)** (`udp-eth` raw L2 Ethernet over IPv4 UDP), LocalTalk over UDP (LToUDP), **TashTalk** USB LocalTalk, **ARAP Dial-In**, AURP (RFC 1504), and dynamic Peer-to-Peer ports into one multi-zone AppleTalk internet with LocalTalk ports for end nodes and for other routers, bidirectional Phase 1 ↔ Phase 2 route/NBP translation, and strict exterior-to-exterior isolation (no Peer A ↔ Peer B, P2P ↔ AURP, or AURP ↔ AURP transit)
- **ARAP & PPP Dial-In / Serial Server (`Sources/ARAPServer`, `aft talk arap` / `aft talk dialin`)** - Unified AppleTalk Remote Access Protocol (ARAP 1.0/2.0 over Apple `OTLib$AR2` `SOH ESC STX` + CRC-16-IBM & DES mutual auth) and Point-to-Point Protocol (PPP RFC 1662 async HDLC framing with 16-bit CCITT FCS, RFC 1661 LCP, RFC 1334 PAP, RFC 1994 CHAP-MD5, RFC 1332/1877 IPCP IPv4/DNS assignment wired directly into `MacIPGateway`'s `UserspaceNATEngine`) with automatic protocol detection (`Auto`, `ARAP`, or `PPP`), regex-free Hayes AT modem emulator/answerer, direct USB-to-serial (`/dev/cu.*`, `/dev/ttyUSB*`), and TCP dial-in (WiModem232 / emulator serial-over-TCP)
- **MacIP Gateway (`Sources/MacIPGateway`, `aft macip`)** - IP-over-AppleTalk (`IPGATEWAY`, DDP type 22) with userspace TCP/UDP/ICMP NAT giving Classic Macs (MacTCP / Open Transport) modern Internet access over AppleTalk, or directly on your network with addresses from its DHCP server
- **Retro HTTP Proxy & TLS Bridge (`Sources/RetroProxy`, `aft proxy`)** - HTTP/1.0–1.1 proxy with `passthrough`, `retro` (HTML/CSS rewriting and WebP/AVIF/PNG to JPEG/GIF image transcoding and upright phone photos, both on macOS), and `wayback` modes for Internet Explorer 4/5 & Netscape, plus a plaintext-to-TLS/STARTTLS bridge (`irc`, `imaps`, `pop3s`, `smtps`, `smtp-starttls`, `nntps`)
- **Chat Rooms (`Sources/AfterTalkChat`, `aft chat`)** - A chat room on this computer that Macs with System 6 to Mac OS 9 join over AppleTalk, with our own [AfterTalk Chat](../classic/README.md) (`ATP`, NBP `AfterTalk Room`) or with [GlobalTalk Chat](https://github.com/kalleboo/GlobalTalk-Chat) (`ATP`, NBP `GlobalTalk Chat ATP 2`), and a client for such rooms
- **Time Server (`Sources/TimeServer`, `aft time`)** - AppleTalk **TimeLord** (`ATP` socket `204`, NBP `TimeLord`) for System 6–8.1 / Apple IIgs and local RFC 4330 **SNTP/NTP** responder (`UDP 123`) for Mac OS 8.5–9
- **Classic Mac & Apple II NetBoot Server (`Sources/NetBootServer`, `aft netboot`)** - Boot New World ROM PowerPC Macs (iMac G3, B&W G3, Power Mac G4, iBook, PowerBook G3/G4) diskless over Ethernet (hold `N` at startup) with a read-only RFC 1350 + RFC 2347/2348/2349 TFTP server (`Mac OS ROM`), safe ProxyDHCP Apple BSDP responder (`AAPLBSDPC`, `yiaddr = 0.0.0.0` so your LAN DHCP server is never disrupted), optional strictly-filtered NetBoot 1.0 BOOTP (`macnc`, off by default), and integrated `AFPServer` over TCP/DSI serving shared read-only system `.img` and per-client writable shadow `.img` files — plus **Apple IIgs (ROM 01/03) & Apple IIe Workstation Card diskless `a2boot`** over AppleTalk NBP/ATP + paired AFP 1.1/2.0 (`ProDOS Info` + `HasConfigInfo`, verified live on Apple IIgs ROM 03 in headless GSport over LToUDP)
- **Live AppleTalk Packet Inspector (`aft talk sniff`, `AppleTalk Tools → Packet Monitor`)** - Real-time protocol dissector (AARP, DDP, RTMP, ZIP, NBP, ATP, ASP, AFP, PAP, AEP, ADSP) with filtering and side-by-side hex/ASCII dump across EtherTalk, LToUDP, TashTalk, and AURP
- **Modern & Vintage Transports** - TCP/IP (DSI, port 548), native EtherTalk (BPF / `AF_PACKET`), **rootless raw Ethernet over UDP (`udp://127.0.0.1:<hubPort>`)** for zero-`sudo` QEMU `-netdev dgram` L2 hubs on macOS & Linux, zero-privilege LocalTalk over UDP (**LToUDP**, `239.192.76.84:1954`), native **TashTalk USB LocalTalk** (1 Mbps UART + RTS/CTS hardware flow control directly over USB serial with no `tashtalkd` required), and **AURP** (RFC 1504 over UDP port 387 for Apple Internet Router, `jrouter`, and GlobalTalk)
- **AppleTalk Zones & Routing** - Full Phase 2 RTMP, ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`), and NBP `BrRq` routed zone browsing across multi-zone AppleTalk internets
- **AFP Client & Server** - Browse and share folders, live read-only classic disk images, and zero-mount bridged remote AFP-over-TCP proxy volumes (`RemoteAFPProxyVolume` for Mac OS X 10.6+, Netatalk, and NAS) over EtherTalk/ASP, LToUDP/ASP, AFP-over-TCP (DSI, port 548), and P2P Trusted Peers simultaneously, with Bonjour (`_afpovertcp._tcp`, Time Machine `_adisk._tcp`) and SLPv1/SLPv2 (UDP 427, RFC 2165/2608 for Mac OS 8.5–9 Network Browser) discovery/advertisement, per-folder P2P access controls, scheduled incremental pull-backups, and client-side `FPGetSrvrMsg` / ASP & DSI Attention server messages and shutdown warnings
- **AppleTalk, LPR & AirPrint Printing (`PAPProtocol`, `AirPrintBridge`)** - Print to classic AppleTalk printers (**LaserWriter**, **ImageWriter II**, **ImageWriter LQ**, **HP DeskWriter**, **EPSON Stylus**, **Color StyleWriter 4100, 4500 and 6500**, and **StyleWriters**, **LaserWriters 300** the **EPSON Stylus COLOR 880** and the **Canon BJC-4550 and BJC-2100** that a Mac shares), host multiple simultaneous virtual AppleTalk printers on distinct ATP/PAP sockets (with pure-Swift PNG & multi-page PDF rendering, 4-color CMYK ribbon & PCL3 color support, optional classic green-bar tractor-feed paper styling, raw spool capture, or CUPS forwarding), run **LaserWriter Utility** over PAP, or bridge physical AppleTalk printers onto **AirPrint / IPP 2.0 / IPP Everywhere** (RFC 8010/8011, PWG 5100.14, pure-Swift Apple `image/urf` & `image/pwg-raster` decoding, FIFO PAP queuing) in both `aft print` and Settings → Printing
- **Program Linking / PPC Toolbox (`Sources/PPCToolbox`, `aft ppc`, `Program Linking`)** - Remote Apple Events over AppleTalk ADSP (`PPCToolBox` NBP discovery, `IPCListPorts`, `PPCStart` with Guest and Users & Groups DES authentication, `PPCWrite`/`PPCRead`/`PPCEnd`) and Mac OS 9 `eppc://` (TCP port 3031 with COBS-ZPE framing and PBKDF2-DES/HMAC-SHA1). Includes pure-Swift WASI-safe `AEDesc` / `'aevt'` binary wire codecs, live `GetAETE` (`'ascr'`/`'gdte'`) scripting dictionary inspection, built-in Finder/Required remote actions (`restart`, `shutdown`, `sleep`, `empty-trash`, `open`, `quit`), and a Platinum **Program Linking** window in AfterTalk
- **Pure-Swift AppleScript Interpreter & Script Editor (`Sources/AppleScriptEngine`, `aft ppc eval`, `aft ppc run`, `Script Editor`, MCP `applescript_run`)** - Cross-platform, WASI-safe AppleScript lexer, parser, real-time syntax highlighter, evaluator, and live `'aete'` term resolver built on `PPCToolbox`. Supports `tell application ... [of machine ... [of zone ...]]` and `eppc://` targets, commands of several words from the program's dictionary (`send message "Hi" in room "Lobby"`), nested `'obj '` object specifiers, `whose` filter clauses (`'test'`/`'cmpd'`/`'logi'`), control flow (`if`, `repeat`, `try`/`on error`), user handlers, `delay`, `log`, and a Classic Mac OS Platinum **Script Editor** window with real-time Light & Dark Platinum syntax highlighting, **Check Syntax / Run / Stop**, **Open Dictionary…**, and **Result / Event Log** panes
- **WebAssembly / WASI Embed, Browser App & Virtual LAN Demo** - Embeddable AppleTalk/AFP station reactor module (`AfterTalkEmbed.wasm`) (see [`docs/WASM_EMBED.md`](WASM_EMBED.md)), the full AfterTalk Platinum app compiled to `wasm32-unknown-wasip1` rendering live in any WebGL2 browser (`scripts/build-wasm-gui.sh` + `scripts/wasm/gui/`), and an interactive browser desktop demo wiring AfterTalk into a pure-JS L2 learning Ethernet switch alongside live Classic Mac OS emulators (`scripts/build-wasm-demo.sh` + `scripts/wasm/demo/`).
- **Classic Mac Archives, Recursive Unpacker & HFS Disk Images (`Sources/ClassicMacArchives`, `aft mac`, `aft afp unpack`, `AFPServer`)** - Pure-Swift, cross-platform (macOS, Linux, WASI) codecs for **MacBinary I/II/III** (`.bin`), **BinHex 4.0** (`.hqx`), **StuffIt Classic & StuffIt 5** (`.sit`, Methods 0, 1, 2, 3, 13, 15/Arsenic), **lossless macOS `.zip` (`__MACOSX` AppleDouble v2)** archives, read-only **Classic HFS / Disk Copy 4.2 / Disk Copy 6.x NDIF (`bcem`) / Apple Partition Map** disk images (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, `.hfv`), and **`ClassicMacUnpacker`** for automatic recursive multi-layer peeling (e.g., `.hqx` → `.bin` → `.sit` → `.zip` → `.dsk`/`.img`/`.smi`) with configurable depth and zip-bomb/size/file-count safety guards. Integrated into Platinum Finder with drag-and-drop & **"Unpack Local Archive Here…"** local upload-and-unpack, **"Unpack All Layers Here"** remote nested unpack (with a dismissible Platinum layer-summary banner), context-menu single-step decode/unpack/extract/export actions (including **"Export as Mac .zip…"** for files and folders), a read-only Platinum HFS Disk Image browser window, MCP `mac_unpack_archive`, and live read-only AFP disk image sharing (`DiskImageVolume`) preserving CNIDs, data/resource forks, 32-byte FinderInfo, dates, and blessed System Folder metadata
- **FSKit Extension** - Native Finder volume support (macOS 26+)
- **Linux FUSE 3 (`Sources/AFPFuse`)** - Pure-Swift `/dev/fuse` mounting via `aft afp mount` and the AfterTalk desktop app (zero `libfuse3-dev` dependency) with automatic single-flight session reconnection, volume/fork recovery, and native Linux **Settings → Mounted Volumes** status and mount management

## AfterTalk Desktop App (Classic Mac OS 9 Platinum Finder)

Build and launch the native multi-window Platinum Finder/Chooser GUI on macOS (Metal) or Linux (SDL3 + OpenGL 3.3 Core with automatic OpenGL ES 3.0 fallback for Raspberry Pi 4/5 V3D GPUs, native Wayland):

```bash
swift run AfterTalkGUI
# Re-open the first-time Setup Assistant anytime (also available under File → Setup Assistant...)
swift run AfterTalkGUI --setup-wizard
```

On first launch, **AfterTalk Setup Assistant** asks for the Computer Name and walks you through system integration (Helper/FSKit on macOS, FUSE 3 on Linux), optional **AppleTalk Router** setup for real vintage Mac hardware, AppleShare file sharing (preconfigured for `~/Public`), all five virtual Classic AppleTalk printers, the Retro Web Proxy (with Classic Mac browser instructions), Discoverable AfterTalk P2P (with an invite link for a friend, or a field for theirs), a chat room and the Lobby, the MCP Server (with copyable Claude Desktop / Cursor / Claude Code config), and optional Classic Mac extras. Starting or stopping any background service is persisted automatically so running services restart on future launches, and every service enabled during setup is pinned to the customizable 1:1 floating Platinum toolbar (also mirrored in the native section-header menu bar icon menu; customize anytime via **Utilities → Customize Toolbar…**, **View → Customize Toolbar…**, or right-clicking the toolbar).

On Linux, install SDL3 (`sdl3.pc` via `pkg-config`), OpenGL 3.3 (or OpenGL ES 3.0+ on Raspberry Pi 4/5 V3D), and `libpng-dev`. `Package.swift` automatically enables `AfterTalkGUI` on Linux when `sdl3.pc` is detected (or when `AFTERTALK_ENABLE_LINUX_GUI=1` is set). Under native Wayland (`SDL_VIDEODRIVER=wayland`), each AfterTalk window is an independent `xdg_shell` toplevel with overflowing `xdg_popup` menus and automatic floating hints for fixed-size toolbars and dialogs on tiling compositors (Sway, Hyprland, Omarchy).

When connected to an AFP server, login greetings, live server broadcast messages, and shutdown countdown warnings appear as dismissible inline Platinum CDEF 21 placards directly below the Finder window status bar (never as focus-stealing modal popups), with native OS notifications (`UNUserNotificationCenter` on macOS, `notify-send` on Linux) when AfterTalk is in the background. Open **Connection & Volume Info** via **File → Connection Info…**, `⌘I` with no item selected in a Finder window, or right-clicking empty space → **Connection & Volume Info…** to view server details, active shutdown status, and the full recorded message history (including dismissed messages).

## Requirements

- **Swift 6.4+**
- **macOS 15+** for the CLI tool and AfterTalk desktop app
- **macOS 26 (Tahoe)** for the FSKit extension app
- **Linux** - Building from source requires Swift 6.4+; prebuilt release packages statically link the Swift runtime (`--static-swift-stdlib`) with a **Debian 12 Bookworm (`glibc 2.36`) compatibility floor** so they run with zero Swift installation on Raspberry Pi OS Bookworm (Debian 12, glibc 2.36) and Trixie (Debian 13, glibc 2.41), Debian 12+, Ubuntu 24.04+, and Arch Linux / Omarchy (`x86_64` & `aarch64`). Raw EtherTalk needs root or, with the packages, membership in the `aftertalk` group (`LToUDP`, `AURP`, and `TCP/DSI` work with zero elevated privileges). The AfterTalk desktop app uses SDL3, OpenGL 3.3 Core (or automatic OpenGL ES 3.0 fallback on Raspberry Pi 4/5 V3D), `libpng`, and `fuse3`.

## Installation & Packaging

### Prebuilt Downloads (GitHub Releases)

Tagged releases (`v*`) publish prebuilt, checksummed artifacts on the [GitHub Releases](https://github.com/codebutler/AfterTalk/releases) page via [`.github/workflows/release.yml`](../.github/workflows/release.yml):

| Platform | Artifact | Notes |
| --- | --- | --- |
| **macOS** | `AfterTalk-<version>-macOS.dmg` | Universal (**Apple Silicon & Intel**, `arm64` + `x86_64`), Developer ID signed, hardened runtime, Apple notarized & stapled (required for `AfterTalkFS.appex` FSKit extension). Includes `AfterTalk.app` (`AfterTalkFS.appex`, `AfterTalkHelper`, and bundled `aft` CLI at `AfterTalk.app/Contents/MacOS/aft`). |
| **Raspberry Pi / Headless Linux** (`arm64`, `amd64`) | `aftertalk-cli_<version>_<arm64\|amd64>.deb` / `AfterTalk-CLI-<version>-linux-<arch>.tar.gz` | Headless `aft` CLI only with **zero GUI dependencies** (`libsdl3`/`libgl1`/`libpng` not required), statically linked Swift runtime (`--static-swift-stdlib`), Debian 12 Bookworm **glibc 2.36+ floor** (runs on Raspberry Pi OS Bookworm & Trixie, Debian 12+, Ubuntu 24.04+), and rootless EtherTalk and ports below 1024 for members of the `aftertalk` group. |
| **Desktop Debian / Ubuntu / Raspberry Pi OS** (`amd64`, `arm64`) | `aftertalk_<version>_<amd64\|arm64>.deb` | Installs `aft`, the AfterTalk desktop app (OpenGL 3.3 Core + automatic OpenGL ES 3.0 fallback on Raspberry Pi 4/5 V3D), resources, desktop entry, icons, statically linked Swift runtime (glibc 2.36+ floor), its own SDL3 library, a `fuse3` dependency, and rootless EtherTalk for members of the `aftertalk` group. |
| **Linux Tarball / Arch** (`x86_64`, `aarch64`) | `AfterTalk-<version>-linux-<arch>.tar.gz` | Prebuilt statically linked Swift runtime binaries, resources, desktop entry, and hicolor icons; consumed directly by `packaging/arch/PKGBUILD-bin` (`aftertalk-bin`). |
| **WebAssembly** | `AfterTalkEmbed-<version>.wasm` | Optimized (`wasm-opt -Oz`) WASI station reactor module verified against all station proofs. |
| **Classic Macs** | `AfterTalkChat-<version>.zip` | AfterTalk Chat for System 6 to Mac OS 9, as MacBinary and as a floppy disk image, and its Control Strip module. |
| **Checksums** | `SHA256SUMS.txt` | Verify with `sha256sum -c SHA256SUMS.txt --ignore-missing` (or `shasum -a 256 -c`). |

**Local packaging & release signing secrets:**
- Local packaging scripts: `scripts/package-macos.sh` (supports `--unsigned`, `--dry-run`, `--arch arm64|x86_64|universal`), `scripts/package-linux.sh` (statically links Swift runtime by default with `--static-swift-stdlib`, emits desktop + headless CLI `.tar.gz`/`.deb` packages, supports `--cli-only` and `--dynamic-swift-stdlib`, plus optional `.AppImage` when `appimagetool` is installed), and `scripts/package-wasm.sh`.
- Validate packaging scripts, `.deb` metadata, workflow YAML, and `PKGBUILD-bin` alignment with `./scripts/validate-release-packaging.sh`.
- Automated macOS Developer ID signing and notarization in `.github/workflows/release.yml` uses the following GitHub Actions repository secrets (gracefully skipped on `workflow_dispatch` dry-runs when unset):
  - `MACOS_CERT_P12` (base64-encoded Developer ID Application `.p12` certificate) and `MACOS_CERT_PASSWORD`
  - `APPLE_NOTARY_KEY_P8` (App Store Connect API `.p8` key, raw PEM or base64), `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`, and `APPLE_TEAM_ID` (default `ZJ9GEQ36AH`)

### Raspberry Pi (64-bit `aarch64`: Pi 3, 4, 5, Zero 2 W)

Prebuilt `arm64` / `aarch64` release packages are compiled inside Debian 12 Bookworm (`glibc 2.36` floor) with `--static-swift-stdlib`, so **no Swift installation is required** and the same binaries run on both **Raspberry Pi OS Bookworm (Debian 12, glibc 2.36)** and **Raspberry Pi OS Trixie (Debian 13, glibc 2.41)**:

- **Headless / Raspberry Pi OS Lite (`aftertalk-cli` — recommended for dedicated bridges, AFP/PAP/NetBoot/Router/ARAP appliances):**
  Zero GUI dependencies (`libsdl3`, `libgl1`, and `libpng` are not required), and rootless EtherTalk after `sudo usermod -aG aftertalk $USER`:
  ```bash
  sudo apt install ./aftertalk-cli_<version>_arm64.deb
  # Or extract the standalone tarball:
  tar xzf AfterTalk-CLI-<version>-linux-aarch64.tar.gz
  ```
- **Raspberry Pi OS Desktop (`aftertalk` — full Platinum GUI + CLI):**
  AfterTalk automatically falls back from Desktop OpenGL 3.3 Core to **OpenGL ES 3.0 (`#version 300 es`)** on Broadcom V3D GPUs (Raspberry Pi 4 / Pi 5), and runs natively on Wayland or X11:
  ```bash
  sudo apt install ./aftertalk_<version>_arm64.deb
  ```

### Arch Linux & Omarchy (`x86_64` / `aarch64`)

Install prebuilt, GPG-signed packages directly from AfterTalk's self-hosted Cloudflare R2 Pacman repository (no AUR helper required):

```bash
# 1. Import and trust the AfterTalk package signing key
curl -fsSL https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/aftertalk-archive-keyring.gpg \
  -o /tmp/aftertalk-archive-keyring.gpg
KEY_FPR="$(gpg --show-keys --with-colons /tmp/aftertalk-archive-keyring.gpg | awk -F: '/^fpr/ { print $10; exit }')"
sudo pacman-key --add /tmp/aftertalk-archive-keyring.gpg
sudo pacman-key --lsign-key "$KEY_FPR"
rm -f /tmp/aftertalk-archive-keyring.gpg

# 2. Add the [aftertalk] repository to /etc/pacman.conf
sudo tee -a /etc/pacman.conf >/dev/null <<'EOF'

[aftertalk]
SigLevel = Required DatabaseOptional
Server = https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/arch/$arch
EOF

# 3. Install (and later upgrade with `sudo pacman -Syu`)
sudo pacman -Syu aftertalk
```

Source-build and binary `PKGBUILD` files also live in [`packaging/arch/`](../packaging/arch/) (`PKGBUILD` / `aftertalk` and `PKGBUILD-bin` / `aftertalk-bin`) for both `x86_64` and `aarch64` (Apple Silicon Asahi/VMs, Raspberry Pi, etc.):

```bash
# Optional: build and install from source (requires Swift 6.4+, sdl3, libgl, libpng, fuse3)
cd packaging/arch
makepkg -si
```

The package installs `/usr/bin/aft`, `/usr/bin/AfterTalkGUI`, `/usr/share/aftertalk/AfterTalk_AfterTalkGUI.resources/`, hicolor PNG app icons (`16x16`–`512x512`), and `/usr/share/applications/aftertalk.desktop` (picked up automatically by Omarchy's Quickshell launcher and standard freedesktop desktops).

**Rootless Native EtherTalk (`aftertalk` group):** The Arch and Debian packages give `aft` and the desktop app the capabilities for raw Ethernet frames (`AF_PACKET`) and ports below 1024. The programs use them only for root and members of the `aftertalk` group, and give them up for everyone else, so that not every account on the computer can read the network. Add yourself, then log in again:

```bash
sudo usermod -aG aftertalk $USER
```

For a binary you built yourself, `sudo setcap cap_net_raw,cap_net_bind_service=ep .build/release/aft` lets everyone who can run it use them.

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

Subcommands: `talk`, `afp`, `print`, `ppc`, `macip`, `time`, `netboot`, `router`, `p2p`, `proxy`, `ana`, `timbuktu`, `mac`, `chat`, `daemon`, `mcp`, `update`.

### AppleTalk Operations (`aft talk`)

**Discover zones** (via RTMP/ZIP, TashTalk, or AURP):
```bash
aft talk zones --interface vmenet0
aft talk zones --ltoudp                                   # Zero-privilege LToUDP (239.192.76.84:1954)
aft talk zones --serial-device auto                       # TashTalk on the only USB serial port
aft talk zones --serial-device /dev/cu.usbserial-FT1234   # Explicit TashTalk USB LocalTalk (1 Mbps, RTS/CTS)
aft talk zones --aurp router.example.com                  # Remote AIR / jrouter / GlobalTalk peer (UDP 387)
```

**Discover servers & NBP entities** (Chooser / InterPoll-style):
```bash
aft talk discover --interface vmenet0
aft talk discover --interface udp://127.0.0.1:15000          # Rootless QEMU L2 Ethernet hub (zero sudo / BPF / vmnet)
aft talk discover --interface vmenet0 --zone "Engineering"
aft talk discover --interface vmenet0 --type =               # All NBP entity types across all zones
aft talk discover --interface vmenet0 --all                  # Same: Workstation, PPCToolBox, TimeLord, Timbuktu, LAN games, etc.
aft talk discover --interface vmenet0 --games --ping         # Active LAN game lobbies with live AEP RTT/jitter & lockstep risk
aft talk discover --interface vmenet0 --type LaserWriter --all
aft talk discover --interface vmenet0 --watch --timeout 5    # Live monitoring
aft talk discover --ltoudp --all
aft talk discover --serial-device /dev/cu.usbserial-FT1234
aft talk discover --aurp router.example.com --zone "GlobalTalk" --all
aft talk discover --slp                                      # Discover AFP-over-TCP servers via SLP (UDP 427)
aft talk discover --bonjour                                  # Discover AFP-over-TCP servers via Bonjour (_afpovertcp._tcp)
aft talk discover --include-bonjour --include-slp            # Combined NBP + Bonjour + SLP discovery
```

In AfterTalk, open **Network → Network Inspector...** (or the Toolbar Utilities menu) for the Classic Mac OS 9 InterPoll-style browser with per-zone NBP entity filtering/sorting, live AEP Echo latency tests, active `AppleTalkRouter` RTMP/ZIP tables, and active `MacIPGateway` leases.

**Resolve address or NBP name** (AARP / NBP lookup):
```bash
aft talk resolve --interface vmenet0 65280.226.254
aft talk resolve --interface vmenet0 Mac9
```

**Echo test / ping** (AppleTalk Echo Protocol, AEP):
```bash
aft talk ping --interface vmenet0 Mac9 --count 4 --size 32
aft talk ping --interface vmenet0 65280.226.254
```

**Unified Remote Computer / Printer Get Info** (progressive multi-protocol probing across NBP, AARP + IEEE OUI vendor, AEP Echo ping, AFP `FPGetSrvrInfo`/`DSIGetStatus`, ANA `0x01`/`0x23`/`0x16`, Timbuktu Pro `GetHostInfo`, Program Linking `IPCListPorts`, PAP status with ImageWriter 2-byte bitmask decoding, and optional authenticated Finder Apple Events — also available via `⌘I` in AfterTalk's Network Map and Chooser):
```bash
aft talk info --interface en0 "Quadra 800"
aft talk info --interface en0 "Quadra 800" --deep --user alex --password-stdin
aft talk info --tcp 192.168.1.50 --json
aft talk info Mac9                       # a plain name means AppleTalk, a name with a dot or port TCP/IP
```
Flags: `--zone <zone>`, `--tcp`, `--port <port>` (default `548`), `--ping-count <n>` (default `3`, `0` to skip), `--timeout <sec>` (default `2.5`), `--deep`, `-u, --user <name>`, `--password-stdin`, and `--json`.

**Inspect live AppleTalk traffic** (real-time packet sniffer & dissector; EtherTalk capture requires standalone BPF access rather than `--mode xpc`, while LToUDP/TashTalk/AURP need no privileges):
```bash
aft talk sniff --interface vmenet0
aft talk sniff --interface vmenet0 --filter nbp,asp,zip --hex
aft talk sniff --ltoudp --count 50
aft talk sniff --aurp router.example.com
```

**Run a unified ARAP & PPP dial-in / serial server** (Auto-detects Apple `AR2`/MNP4 ARAP vs RFC 1662 PPP over USB serial, real modem, or WiModem232/emulator TCP):
```bash
# Auto-detect ARAP & PPP on TCP port 2323 (QEMU / SheepShaver / Basilisk II on this computer;
# add --tcp-host 0.0.0.0 for a WiModem232 or other computers)
aft talk dialin --tcp-port 2323 --guest --network 500 --zone "Dial-In" \
  --ppp-subnet 192.168.200.0/24 --ppp-dns 1.1.1.1 --ppp-secondary-dns 8.8.8.8

# PPP-only dial-in with CHAP-MD5/PAP user auth and userspace NAT
AFTERTALK_ARAP_PASSWORD="<password>" aft talk arap --ppp \
  --tcp-port 2323 --user powerbook --ppp-auth auto \
  --ppp-subnet 192.168.200.0/24 --ppp-dns 1.1.1.1

# USB-to-serial null-modem cable at 57,600 bps with DES/CHAP auth + EtherTalk LAN bridge
AFTERTALK_ARAP_PASSWORD="<password>" aft talk arap \
  --serial /dev/cu.usbserial-FT232R --baud 57600 \
  --user powerbook --network 500 --zone "Dial-In" \
  --bridge-port vmenet0:100-105:Engineering

# Real Hayes/V.34 modem answering incoming phone calls (RING -> ATA -> CONNECT)
aft talk dialin --serial /dev/ttyUSB0 --baud 57600 --modem-answer --guest

# Discover available USB serial devices
aft talk dialin --list-serial-ports
```

Supported PPP flags on `aft talk arap` / `aft talk dialin`: `--protocol <auto|arap|ppp>`, `--ppp`, `--ppp-subnet <cidr>`, `--ppp-gateway <ip>`, `--ppp-pool-start <ip>`, `--ppp-pool-end <ip>`, `--ppp-dns <ip>`, `--ppp-secondary-dns <ip|none>`, `--ppp-auth <auto|pap|chap|none>`, `--ppp-mru <bytes>`, `--no-icmp-proxy`, and `--host-port <port>` (repeatable; lets PPP clients reach a service on a non-standard port of this computer).

In AfterTalk, configure protocol mode (`Auto (ARAP & PPP)` / `ARAP Only` / `PPP Only`), serial/TCP dial-in ports, PPP IPv4 subnet/DNS, user accounts, and AppleTalk network/zone in **Settings → Dial-In**, and monitor live connected ARAP & PPP dial-in Macs (protocol, assigned address, bytes in/out) and session logs in the dedicated **Dial-In Activity** window. PPP clients can reach host-local AfterTalk services directly at the virtual PPP gateway IP (for example, pointing a browser's HTTP proxy at `<gatewayIP>:<proxyPort>`, e.g. `192.168.200.1:1984`, or connecting to AFP `:548` / LPR `:515`), even offline or across Wi-Fi IP changes. The gateway only passes traffic to the standard ports of AfterTalk's own services on the host (LPR `515`, AFP `548`, Retro Proxy `1984`, Program Linking `3031`, the TLS Bridge presets, and UDP `123` / `427`); other host ports, and loopback or link-local addresses, are refused. `aft daemon` also adds the ports of its own AFP, LPR and Retro Proxy services and those listed in `additional_host_ports` of the `macip` service; PPP dial-in (`arap`) works the same way.

### Serverless P2P Trusted Peers (`aft p2p`)

Connect AfterTalk instances (native macOS/Linux desktop, `aft`, and the browser `/demo/`) and bridged Classic Macs over the Internet without port forwarding or a central server. Uses persistent hybrid post-quantum identities and encryption (ML-DSA-65 + Ed25519, ML-KEM-768 + X25519; [`P2P_PROTOCOL.md`](P2P_PROTOCOL.md), Sections 2.1 and 4.4), Trystero/Nostr signaling, standard WebRTC DataChannels (`libdatachannel` native ↔ browser `RTCPeerConnection` with STUN/TURN), automatic network-range collision remapping, and strict exterior isolation (never transit-bridges Peer A ↔ Peer B, P2P ↔ AURP, or AURP ↔ AURP; `--bridge` only bridges a trusted peer to your own directly connected local segments and never leaks remote networks learned from external routers such as Apple Internet Router or GlobalTalk):

```bash
# Show your persistent peer code (aft1...), its link, and short fingerprint
aft p2p id

# Create a single-use 7-day auto-approve invite link with preset permissions
aft p2p invite --apple-share --printing --bridge

# Send a signed trust request to a friend's peer code or invite link
aft p2p trust aft1... --note "Hey from 68kMLA!"

# Review status, approve pending requests, revoke, or block peers
aft p2p status
aft p2p approve A7F2-91C4 --printing --bridge
aft p2p revoke A7F2-91C4
aft p2p block A7F2-91C4
aft p2p unblock A7F2-91C4
aft p2p ignore A7F2-91C4
aft p2p cancel A7F2-91C4
aft p2p permissions A7F2-91C4 --apple-share --printing --no-bridge
aft p2p share-acl A7F2-91C4 "Public" read_only

# Browse live online peers advertising on the public Directory (marks peers on an incompatible P2P protocol version)
aft p2p directory

# Run the P2P Trusted Peers daemon (optionally sharing local folders; real-time game DDP prioritization
# and automatic safe soft-seed local AppleTalk LAN bridging for bridged peers are on by default)
aft p2p run --visibility discoverable --name "Eric's Mac" --zone "Eric's Lab"  # Without --zone, the zone is "Eric's Mac"
aft p2p run --visibility public --name "Eric's Mac" --share "Public=~/Public"
aft p2p run --interface en0 --interface ltoudp   # bridge specific local AppleTalk interfaces (soft-seed)
aft p2p run --no-auto-lan-bridge                 # opt out of automatic soft-seed local LAN bridging
AFTERTALK_TURN_PASSWORD=... aft p2p run --turn-server turn.example.com:3478 --turn-username alice   # TURN relay; add --relay-only to never connect directly
aft p2p run --trust aft1...                      # send a trust request on startup (repeatable)
aft p2p run --auto-approve-peer aft1... --bridge-lan   # trust requests are granted to these peers only (repeatable); `--auto-approve` alone approves everyone and works only with loopback --relay test relays
aft p2p run --join-lobby                         # chat in the Lobby with everyone linked through peers ("/trust Studio" makes Studio one once the person there agrees,
                                                 # "/msg Studio Hello" writes to its user alone, "/block Studio" hides what comes from there, "/picture photo.png" shows a picture to all;
                                                 # files with a trusted peer: "/send Studio ~/Read Me", "/save Studio [folder]", "/stop Studio [file]")
aft p2p run --join-lobby --no-lobby-messages-from-anyone   # only peers may write to you alone
aft p2p run --no-lobby                           # don't pass on what people say in the Lobby, or let Macs in

# Encrypted passphrase-protected identity backup & restore
aft p2p export --out ~/aftertalk-id.aftkey --passphrase-stdin
aft p2p import ~/aftertalk-id.aftkey --passphrase-stdin
```

In AfterTalk, configure Peer Sharing, toggle **Automatically bridge local AppleTalk LAN for bridged peers** (enabled by default, using safe `.softSeed` probing so an existing LAN seed router is joined non-seed without conflicting broadcasts and automatically handing off whenever you run your own **AppleTalk Router**), manage **Trusted** peers, verify full 64-character public key fingerprints on **Requests**, browse **Directory**, and generate invite links in **Settings → Peers**, monitor live connected peers, signaling relays, and events in **Peers Activity**, and configure per-folder Peer Access permissions in **Settings → AppleShare**.

### Model Context Protocol Server (`aft mcp`)

Expose all AfterTalk capabilities (**69 native tools across 6 profiles**, **17 `aftertalk://` resources and URI templates**, and **8 guided prompts**, one of which installs [AfterTalk Chat](../classic/README.md) on a classic Mac) — AppleTalk discovery/probing/packet dissection (`talk_probe`), network time queries (`time_query`), update checks (`app_update_check`), AFP file sharing & password changes (`afp_change_password`, plus live `aftertalk://transfers` status & MCP `notifications/progress`), Classic Mac resource/icon/archive/disk-image inspection, 68K disassembly, media decoding (`mac_decode_media`), & recursive multi-layer unpacking (`mac_unpack_archive`), AppleTalk, LPR, LaserWriter Utility (`print_utility`) & AirPrint printing, all **12** managed background services (including Scheduled Backups `backup` and AirPrint IPP 2.0 Bridge `airprint_bridge`), Serverless P2P Trusted Peers, Program Linking (Remote Apple Events), AppleScript (`applescript_run`), bidirectional Classic Mac clipboard sync (`ppc_clipboard_*`, `timbuktu_clipboard_*`), Apple Network Assistant (ANA/ARD) remote administration, screen capture, Share Screen broadcasting, mouse/keyboard control, real-time two-way Text Chat, Audio Announce, dual-fork Copy Items, and Quit Applications (`ana_discover`, `ana_command`, `ana_screenshot`, `ana_input`, `ana_share_screen`, `ana_chat`, `ana_announce_audio`, `ana_copy_items`, `ana_quit_apps`), Timbuktu Pro remote observation, control, and FlashNotes (`timbuktu_discover`, `timbuktu_info`, `timbuktu_screenshot`, `timbuktu_input`, `timbuktu_flashnote`), OS mounts, and live AfterTalk desktop app inspection & control — to AI agents such as Claude Desktop, Cursor, and Claude Code using the official Swift MCP SDK:

```bash
# Auto-attaches to the running AfterTalk desktop app over an owner-only Unix socket (mcp.sock),
# or seamlessly falls back to standalone headless mode when AfterTalk is not running
aft mcp

# Standalone headless server with optional read-only safety or subset of profiles
aft mcp --read-only              # --read-only and --profile always run standalone
aft mcp --standalone --profile core,services,remote --default-interface vmenet0

# Streamable HTTP MCP endpoint on localhost (127.0.0.1:8748/mcp)
# (prints the bearer token that clients must send)
aft mcp --standalone --transport http --port 8748

# The same, with your own token
AFTERTALK_MCP_TOKEN="$(openssl rand -hex 32)" aft mcp --standalone --transport http --auth-token-env AFTERTALK_MCP_TOKEN
```

`service_status` and `service_action` answer with the same fields for the desktop app's services as for those of `aft mcp` and the daemon. The app adds `gui_service_id`, `kind`, `managed_by`, and `is_running`.

The HTTP endpoint answers only requests with `Authorization: Bearer <token>` (otherwise `401`), also on localhost. The desktop app has no HTTP endpoint: assistants reach it through `aft mcp` and are approved once in **Settings → MCP**.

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

In AfterTalk, configure the built-in MCP bridge, open **Agent Instructions…** for per-agent setup tabs (Claude Code, Claude Desktop, Codex, Cursor, VS Code, and Other), and review/approve first-time MCP clients or revoke access in **Settings → MCP**, and inspect live tool activity in the dedicated **MCP Activity** window (accessible from the **MCP** toolbar button or **Settings → MCP → Activity…**).

### Built-in AppleTalk Router (`aft router`)

Bridge EtherTalk (Phase 2 802.3 LLC/SNAP and optional Phase 1 Ethernet II `0x809B` / `0x80F3`), **UDP Ethernet (QEMU)** (`udp-eth` zero-root raw L2 Ethernet over IPv4 UDP for QEMU `-netdev dgram` & `l2_hub.py`), LocalTalk over UDP (LToUDP), **TashTalk USB LocalTalk**, AURP (RFC 1504), ARAP dial-in, and dynamic Peer-to-Peer ports into one multi-zone AppleTalk internet. Non-extended LocalTalk ports (`ltoudp`, `tashtalk`) serve Phase 1 and later Macs, and other routers on the same LocalTalk learn every network and zone from them, so LocalTalk can join two routers; pass `--phase1-transition` to also serve EtherTalk Phase 1 Ethernet II framing on Ethernet and UDP Ethernet ports:

```bash
# Seed EtherTalk (nets 100–105, zones Engineering & QA) + bridge LToUDP (net 200)
aft router start \
  --port vmenet0:100-105:Engineering,QA \
  --port ltoudp:200-200:LocalTalk

# Enable EtherTalk Phase 1 (0x809B / 0x80F3) transition routing on Ethernet ports
aft router start \
  --phase1-transition \
  --port en0:100:Engineering \
  --port ltoudp:200:LocalTalk

# Bridge a real LocalTalk/PhoneNET Mac via TashTalk USB adapter (net 300) to EtherTalk
# (omit the device path or use `tashtalk@auto:...` for the only USB serial port,
#  with automatic USB hotplug reconnect recovery enabled by default; pass `--no-tashtalk-hotplug` to disable)
aft router start \
  --port en0:100-105:Engineering \
  --port tashtalk@auto:300:PhoneNET

# Non-seed Ethernet (bootstraps via ZIP GetNetInfo) + AURP exterior router peer (UDP 387)
aft router start \
  --port en0:nonseed \
  --aurp-peer air.globaltalk.example:387

# Bridge a zero-root QEMU Classic Mac VM (`-netdev dgram` / `l2_hub.py`) to LToUDP or another QEMU hub
aft router start \
  --port udp-eth://127.0.0.1:15000:100-105:ZoneA \
  --port udp://127.0.0.1:15001:200-205:ZoneB
```

An AURP tunnel that can't be opened doesn't stop the router. `aft router start` and **Router Activity** say why, for example that the peer's name was not found or that another program has the UDP port, and the router tries again every 15 seconds. While a peer does not answer, its name is looked up again, so that it can move to another address.

In AfterTalk, configure router ports in **Settings → Router** and monitor live port telemetry, RTMP routing tables, ZIP zones, router events, and blocked packets in **Router Activity**.

**Firewall (`PacketFirewall`)**: datagrams from AURP tunnels, peers, and ARAP callers, and those that another router on the cable passes on, are checked before they are forwarded. MacIP packets between two Macs and PPP packets between two callers go through the same IP checks. There is no option. Blocked datagrams are counted as `firewall` in the router's counters, and listed by reason and sender in the status of `aft router start`, in **Router Activity → Firewall**, and as `blocked` in the router status over MCP:

| Rule | What is blocked |
|------|-----------------|
| `malformed_ddp`, `_nbp`, `_rtmp`, `_zip`, `_aep`, `_atp`, `_adsp`, `_ip` | Names over 32 characters, lengths that do not fit, and numbers that the protocol does not have |
| `forged_sender` | A tunnel's datagram from an address of a cable here or of another tunnel, a lookup whose answers would go there, IP from a loopback, multicast, or broadcast address |
| `sent_to_itself` | Same sender and receiver (LAND, CVE-1999-0016) |
| `remote_routing` | RTMP Data to socket 1 from another network |
| `remote_zone_change` | ZIP Notify (also CVE-2009-1236) or GetNetInfo Reply to socket 6 from another network |
| `broadcast_echo` | Echo requests to a whole network, lookups answered to one |
| `ping_of_death` | IP fragments that end beyond 65,535 bytes (CVE-1999-0128) |
| `syn_flood` | More than 100 new TCP connections to one Mac in a second, or more than 50 of them from one sender |
| `unsolicited_from_internet` | MacIP connected directly to the network: new TCP connections, UDP, and pings from an internet address that the Mac did not contact in the last 10 minutes |

### Apple Network Assistant (`aft ana`)

Discover and administer Classic Macs (ANA 3.6–4.0 & Classic ARD 1.0–1.2) and Mac OS X (ARD 1.0–1.2) workstations using the authentic **`NetCommander`** wire protocol over **AppleTalk DDP** (`--transport ethertalk`, static socket `0x27`, DDP type `0xAF`, NBP `"MLS 2.0"`, plus `--ltoudp`, `--serial-device` TashTalk, or `--aurp`) or **IPv4 UDP port `3283`** (`--transport udp`). Supply passwords via `--password-stdin` or `AFTERTALK_PASSWORD` (Classic default: `xyzzy`):

```bash
# Discover workstations via AppleTalk NBP ('MLS 2.0') or UDP 3283 subnet probe (0x15->0x06)
aft ana list --interface vmenet0
aft ana list --interface vmenet0 --all-zones
aft ana list --ltoudp
aft ana list --transport udp --target 255.255.255.255

# Poll unauthenticated 226-byte workstation status beacon (0x14->0x01)
aft ana status --interface vmenet0 "Lab PowerMac G3"
aft ana status --transport udp 192.168.10.21

# Fetch hardware & software inventory report (DDP Classic Hash32 or UDP ARD 1.2 DHEX)
AFTERTALK_PASSWORD="xyzzy" aft ana info --interface vmenet0 "Lab PowerMac G3"
aft ana info --transport udp --user admin --password-stdin 192.168.10.21

# Send administrator text message dialog (0x1E), real-time two-way Text Chat (0x35/0x36), & Screen Curtain lock/unlock (0x1F)
aft ana message --interface vmenet0 --password-stdin "Lab PowerMac G3" "Save your work before 3:00 PM."
aft ana chat --interface vmenet0 --admin-name "AfterTalk" "Lab PowerMac G3"
aft ana chat --interface vmenet0 --message "Ready for lab demo?" --wait-reply 15 --show-typing "Lab PowerMac G3"
aft ana chat --transport udp --user admin --password-stdin 192.168.10.21
aft ana lock --interface vmenet0 --password-stdin --message "Eyes on the front of the room." "Lab PowerMac G3"
aft ana unlock --interface vmenet0 --password-stdin "Lab PowerMac G3"

# Observe/control remote screen PNG (0x23/0x03/0x05) and send remote mouse/keyboard input (0x20)
aft ana observe --transport udp --password-stdin 192.168.10.21 --out /tmp/mac-screen.png
aft ana observe --interface vmenet0 --password-stdin --out screen.png "Lab PowerMac G3"
aft ana observe --interface vmenet0 --password-stdin --control --click 16,10 --out after.png "Lab PowerMac G3"
aft ana input --transport udp --password-stdin 192.168.10.21 --action click --x 120 --y 80
aft ana input --transport udp --password-stdin 192.168.10.21 --action key --key o --modifiers command
aft ana input --transport udp --password-stdin 192.168.10.21 --action type --text "Hello Classic Mac"

# Share a host display, specific window, or PNG/PPM image onto a Classic Mac screen (0x23 sub=4 + 0x03 tile/CLUT stream + 0x05 ARQ)
# Uses native ScreenCaptureKit on macOS and Wayland grim PPM / X11 ffmpeg x11grab on Linux.
aft ana share-screen --list-sources
aft ana share-screen --transport udp --password-stdin --display 1 --fps 5 --duration 30 192.168.10.21
aft ana share-screen --transport udp --password-stdin --window "Keynote" --fps 5 --duration 30 192.168.10.21
# One window on Linux never shows what covers it: X11 needs the Composite extension; on Sway and Hyprland the picture stands still meanwhile (menus and notifications can show)
aft ana share-screen --interface vmenet0 --password-stdin --image slide.png --duration 15 "Lab PowerMac G3"
aft ana share-screen --interface vmenet0 --password-stdin --image photo.png --encoding 8bit "Lab PowerMac G3"

# Copy Items (0x28/0x0F/0x2A/0x02 dual-fork push without File Sharing) & Quit Applications (0x41)
aft ana copy --interface vmenet0 --password-stdin "Lab PowerMac G3" ./SimpleText_1.4.bin --dest desktop --replace --open
aft ana copy --transport udp --password-stdin 192.168.10.21 ./MyFolder --dest "Macintosh HD:Apps"
aft ana quit --interface vmenet0 --password-stdin --all "Lab PowerMac G3"

# Open applications (0x42), Empty Trash (0x26), Log Out (0x41), Rename, Privileges, Ping (0x2D->0x2E), Power (0x3D) & WoL (0x1388)
aft ana privileges --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana rename --interface vmenet0 --password-stdin "Lab PowerMac G3" "Lab G3 Station 1"
aft ana launch --interface vmenet0 --password-stdin "Lab PowerMac G3" "SimpleText"
aft ana empty-trash --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana logout --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana ping --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana restart --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana shutdown --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana sleep --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana wake --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana wol 00:0A:95:10:21:01

# Audio Announce (one-way broadcast: WAV file, tone/chime, or live mic; 0x32 cmd=1 / 0x33)
aft ana announce --interface vmenet0 "Lab PowerMac G3" --chime
aft ana announce --transport udp 192.168.1.50 --file announcement.wav --codec mace3
aft ana announce --transport udp 192.168.1.50 --tone 880 --duration 1.0 --codec pcm
aft ana announce --interface vmenet0 "Lab PowerMac G3" --mic --duration 15

# Two-Way Voice Talk intercom (full-duplex mic/speaker; 0x32 cmd=2 / 0x33)
aft ana talk --transport udp 192.168.1.50 --codec pcm --duration 30
```

In AfterTalk, open **Chooser → Remote Control** to browse unified AppleTalk `"MLS 2.0"` (ANA/ARD), `"Timbuktu Host"` (Timbuktu Pro), & `"PPCToolBox"` (Program Linking) workstations across all Settings-selected interfaces plus IPv4 UDP `3283`, `timbuktu://` UDP `407`, and `eppc://` TCP `3031` (**Add IP…**), open live Observe/Control Remote Screen windows (featuring 1-click **1× native PNG screenshots** via `⌘⇧S`, live off-thread **animated GIF89a screen recording** via `⌘⇧R` with a Platinum recording LED/timer indicator, and a **Keys ▾** menu for host-intercepted Classic Mac combos including `Cmd+Shift+3`, `Cmd+Shift+4`, `Cmd+Opt+Esc`, `Cmd+Power`, `Cmd+Tab`, `Help`, `Clear`, `Forward Delete`, and `F1`–`F15`), broadcast a host display, specific host window, PNG/PPM image, or another Classic Mac screen via **Share Screen…** (`ScreenCaptureKit` on macOS, Wayland `grim` PPM / X11 `ffmpeg x11grab` on Linux), broadcast **Audio Announce** or two-way **Voice Talk** (**Announce / Talk…** from Chooser or **Actions…** in the Remote Screen toolbar), launch real-time two-way **Text Chat…** windows, send FlashNotes, jump straight into Program Linking for any host, inspect Hardware & Software Inventory, push dual-fork files/folders (**Copy Items…** with optional **Copy and Open**), quit running applications (**Quit Applications…**), send messages, lock screens, or run remote admin/power actions.

### Timbuktu Pro Remote Control (`aft timbuktu`)

Discover, observe, control, and send FlashNotes (with optional file attachments) to Classic Macs running **Farallon / Netopia Timbuktu Pro** (including pre-ANA 68k Macs on System 7.5.5 / 7.6.1 as well as PowerPC Mac OS 8/9) over **AppleTalk ATP + ADSP** (EtherTalk, rootless `udp://`, `--ltoudp`, `--serial-device` TashTalk, or `--aurp`) or **TCP/IP** (`--transport tcp`, UDP port `407` + dynamic TCP streams). Supply passwords via `--password-stdin` or `AFTERTALK_PASSWORD` (omit `--user` for Guest access):

```bash
# Discover Timbuktu hosts via AppleTalk NBP ('Timbuktu Host', 'Timbuktu Host Windows', 'Timbuktu')
aft timbuktu list --interface vmenet0
aft timbuktu list --ltoudp

# Query host name, machine info, auth method (Double-Pass DES / Legacy), and service capabilities
aft timbuktu info --interface vmenet0 "Quadra 800"
aft timbuktu info --transport tcp 192.168.10.25

# Capture a live Observe screenshot (Guest or Registered User Double-Pass DES auth) to PNG
aft timbuktu observe --interface vmenet0 "Quadra 800" --out /tmp/mac-screen.png
AFTERTALK_PASSWORD="<password>" aft timbuktu observe \
  --interface vmenet0 --user testuser "Quadra 800" --out /tmp/mac-screen.png

# Timbuktu Pro 1.x-2.x hosts accept passwords only in a form others on the network can read, so allow it first
AFTERTALK_PASSWORD="<password>" aft timbuktu observe --allow-cleartext-password \
  --interface vmenet0 --user testuser "Old Mac" --out /tmp/mac-screen.png

# Inject remote mouse and keyboard input in Control mode (with optional before/after PNGs)
aft timbuktu input --interface vmenet0 --user testuser --password-stdin \
  --double-click 755,55 --before-out before.png --after-out after.png "Quadra 800"
aft timbuktu input --interface vmenet0 --user testuser --password-stdin \
  --type "Hello System 7!" --press-return "Quadra 800"
aft timbuktu input --interface vmenet0 --user testuser --password-stdin \
  --key cmd+shift+3 "Quadra 800"
aft timbuktu input --interface vmenet0 --user testuser --password-stdin \
  --key f15 --modifiers command "Quadra 800"

# Send a FlashNote message with optional file attachments (Service 2)
aft timbuktu flashnote --interface vmenet0 --user testuser --password-stdin \
  --attach ./readme.txt "Quadra 800" "Check out this file from AfterTalk!"

# Bidirectional clipboard sync via Timbuktu Pro Service 4 (UTF-8<->MacRoman/CR, PNG<->PICT v2)
aft timbuktu clipboard get --interface vmenet0 "Quadra 800"
aft timbuktu clipboard get --interface vmenet0 "Quadra 800" --out /tmp/mac-clip.png
aft timbuktu clipboard set --interface vmenet0 "Quadra 800" "Hello from modern Mac!"
aft timbuktu clipboard set --interface vmenet0 "Quadra 800" --file ./screenshot.png
```

### MacIP Gateway (`aft macip`)

Provide IPv4/Internet connectivity to Classic Macs running MacTCP or Open Transport over AppleTalk (`IPGATEWAY`, DDP type 22 + userspace NAT):

```bash
# Start the MacIP Gateway on every Ethernet network and LocalTalk over UDP
aft macip start --subnet 192.168.199.0/24 --dns 1.1.1.1

# Or on one network only
aft macip start --interface vmenet0 --subnet 192.168.199.0/24 --dns 1.1.1.1
aft macip start --interface ltoudp --name "Studio"

# Also let clients reach a Retro Proxy on a non-standard port (repeatable)
aft macip start --interface ltoudp --host-port 8080

# Connect Macs directly to your network, with addresses from its DHCP server...
sudo aft macip start --direct
# ...or from a range that nothing else uses
sudo aft macip start --direct --pool-start 192.168.1.200 --pool-end 192.168.1.220
```

**DNS**: without `--dns`, Macs are told to ask the gateway's address. It passes their questions (UDP and TCP port 53) to this computer's DNS server, also after that changes, for example on another network. With `--dns`, Macs ask that server themselves.

**Directly on your network (`--direct`)**: each Mac gets an address of the local network instead of sharing this computer's. AfterTalk asks the network's DHCP server (RFC 2131) for one for each Mac, or takes one from `--pool-start` to `--pool-end` after checking that nothing answers for it (RFC 5227). It answers ARP requests for these addresses with this computer's own hardware address, so it also works over most Wi-Fi networks, and it changes no network settings. An address that a Mac was set to by hand works too, if it is free.

- **Rights:** root on Linux. On macOS the AfterTalk helper (`--mode xpc`, and the desktop app by itself) or `sudo`.
- **Interface:** the one this computer uses for the internet, or `--lan-interface <name>`. AfterTalk follows when this computer moves to another network.
- **The gateway's address** is this computer's address, where Macs reach AfterTalk's own services, as below.
- **Limits:** other computers can open connections to the Macs, but this computer itself can't. Macs receive no broadcasts or multicasts from the network. Guest networks, and access points that isolate their clients, may not let the packets through. A DHCP server that runs on this same computer can't be used: set a range.
- **Firewall:** the checks of `PacketFirewall` apply, and the internet can't open connections to the Macs, even without address translation (`unsolicited_from_internet`).

The gateway answers only Macs on its own cable, and on cables that a router joins directly to it (distance 0 in that router's RTMP Data). Macs behind an AURP tunnel, with a peer, or more than one router away get no answer.

In `aft daemon` and MCP, the `macip` service takes `"mode": "direct"`, and optionally `pool_start`, `pool_end`, and `lan_interface`.

In AfterTalk, configure the MacIP Gateway in **Settings → MacIP** and monitor active client IP leases in **AppleTalk Tools → MacIP Leases** (via the **Leases…** button in the Settings header). MacIP clients can also point their browser's HTTP proxy directly at `<gatewayIP>:<proxyPort>` (for example, `192.168.199.1:1984`) — as well as host-local AFP (`:548`) and LPR (`:515`) — because the userspace NAT engine maps virtual `gatewayIP` traffic to host loopback (`127.0.0.1`). The gateway only passes traffic to the standard ports of AfterTalk's own services on the host (LPR `515`, AFP `548`, Retro Proxy `1984`, Program Linking `3031`, the TLS Bridge presets, and UDP `123` / `427`); other host ports, and loopback or link-local addresses, are refused.

### Retro HTTP Proxy & TLS Bridge (`aft proxy`)

Browse modern HTTPS websites from Classic Mac browsers (Internet Explorer 4/5, Netscape Communicator, iCab) and bridge plaintext TCP clients (IRC, IMAP, POP3, SMTP, NNTP) to modern TLS 1.3 / STARTTLS:

```bash
# Run HTTP proxy (with optional TLS bridge presets or custom forwards)
aft proxy serve --port 1984 --transform retro --preset irc

# Run Retro HTTP proxy standalone (modes: passthrough, retro, wayback)
aft proxy http --host 0.0.0.0 --port 1984 --transform retro --max-image-width 640
aft proxy http --port 1984 --transform wayback --wayback-date 19991231

# List built-in TLS bridge presets (irc, imaps, pop3s, smtps, smtp-starttls, nntps)
aft proxy tls --list-presets

# Run TLS bridge standalone with a preset or custom localPort:remoteHost:remotePort[:none|smtp|imap|pop3] rule
aft proxy tls --preset irc --forward 1143:imap.example.com:993:none
```

The HTTP proxy serves only clients on private or directly attached networks. It does not connect them to services on this computer or to link-local addresses, however the address is written, and opens `CONNECT` tunnels only to ports 443, 563, and 8443. Other computers on the LAN stay reachable. A site that has once worked over HTTPS is never requested over plain HTTP again while the proxy runs. Cookies marked `Secure` reach the browser with `aftertalk-https.` before their value, which the proxy takes off again, and only go out over HTTPS. Other sites get only the origin of the referring page (`Referer`), and none over HTTP if that page came over HTTPS. Pages are cut off where they would need more than about 300,000 elements.

In AfterTalk, configure the Retro HTTP Proxy and TLS Bridge forwards in **Settings → Proxy** and inspect live request/connection logs in **Proxy Activity**.

### Time Server (`aft time`)

Synchronize Classic Mac clocks via AppleTalk **TimeLord** (`ATP` socket `204`, NBP `TimeLord`) for System 6–8.1 / Apple IIgs and/or local RFC 4330 **SNTP/NTP** (`UDP 123`) for Mac OS 8.5–9:

```bash
# Start both TimeLord (AppleTalk ATP, on every network) and SNTP/NTP (UDP 123)
aft time serve

# Serve TimeLord only, and only over LToUDP (local wall-clock time is default; pass --gmt for UTC)
aft time serve --interface ltoudp --no-sntp --name "Studio Time"

# Serve SNTP only on an unprivileged UDP port
aft time serve --no-timelord --sntp-port 1123

# Query a TimeLord server over AppleTalk or an SNTP/NTP server over UDP
aft time query --interface en0
aft time query --sntp 127.0.0.1 --port 123
```

In AfterTalk, configure TimeLord and SNTP in **Settings → Time Server**.

### Chat Rooms (`aft chat`)

Open a chat room that Macs with System 7 to Mac OS 9 join with the free program [GlobalTalk Chat](https://github.com/kalleboo/GlobalTalk-Chat/releases) 1.2 by Karl Baron, or Macs with System 6 to Mac OS 9 with our own [AfterTalk Chat](../classic/README.md). Both programs can be in the same room. Without `--interface` or `--transport`, the room is open on every Ethernet network and on LocalTalk over UDP, also on those you connect later, and people on all of them talk in the same room. It appears in the programs' lists of rooms, in the zone of each network. You can take part from the command line too, also in rooms that a Mac hosts:

```bash
# Open a room, and write in it (one message per line, /me waves for an action, /picture photo.png for a picture)
aft chat serve --name "Lounge" --join

# Only host the room, on one network
aft chat serve --interface ltoudp --name "Lounge"

# Find rooms, take part in one, or send a single message
aft chat rooms --interface en0
aft chat join "Lounge" --interface en0
aft chat send "Lounge" "The printer is free" --computer-name Attic --interface en0
```

- A room name has at most 26 characters and a nickname at most 30, all of the Mac's character set (MacRoman). A message has at most 500, of any language.
- AfterTalk Chat on a classic Mac shows emoji and the letters of most European languages, and picks emoji from a palette or by name (`:tada:`). Macs with GlobalTalk Chat get the names.
- The desktop app shows emoji as pictures wherever it shows text, with the same 12 by 12 dots as AfterTalk Chat on a color Mac, never smoothed, and takes them in text fields. Chat windows have the same palette, with a search field, and turn a typed `:tada:` into the emoji. One picture stands for all skin colors, a flag shows as its two letters, and the 20 newest emoji show their name.
- Who uses AfterTalk or `aft` has the computer's name as the nickname, in every room. `--computer-name` changes it for one command.
- Messages can have bold, italic and underlined text in six colors, between AfterTalk, the Lobby and AfterTalk Chat on classic Macs: the **Style** menu, its keys, and buttons beside the text field. Black and white Macs show colored text in black. Macs with GlobalTalk Chat, rooms that they host, and `aft chat` have plain text. Claude can read and write styles with `runs` in `list_messages`, `send_message`, `p2p_lobby_messages` and `p2p_lobby_send`.
- A right-click on a message in the desktop app has **Reply** and **React**, and AfterTalk Chat has both in its **Chat** menu and on a Control-click. A reply shows a short quote of what it answers. Reactions are shown below the message in the desktop app and as a line of text on classic Macs; the same one again takes it back. Both work in rooms, in the Lobby and in messages to one person. Claude uses `reply_to` and `react_to` in `send_message` and `p2p_lobby_send`, except in messages to one person. In a terminal they are only shown, and Macs with GlobalTalk Chat get them as text.
- Rooms that AfterTalk hosts take pictures: PNG and PICT files, and on macOS whatever the system can open. The desktop app has a button beside the text field, paste and drop, and shows the picture before it goes out. AfterTalk Chat has **Send Picture...** in its **Chat** menu, for PICT files, and paste. With `aft chat serve --join`, `/picture photo.png` sends one. Claude uses `picture` with the path of a file in `send_message`. Only the dots are kept, at most 640 by 480, for the last 50 pictures. AfterTalk Chat shows them at up to 200 by 150 dots, in 256 colors or black and white. Macs with GlobalTalk Chat get `[Picture, 400 x 300]`. Rooms that others host take none.
- In the Lobby a picture has at most 320 by 240 dots in the 256 colors of a classic Mac. Pictures of trusted peers show by themselves. One from anyone else stays closed until you right-click it and choose **Show Picture**, and only then it is fetched, from its sender or from another computer that has it. Only the newest 10 pictures of a computer can be opened, and only while someone who has the picture is there. Classic Macs see the pictures of trusted peers, and `[Picture, 320 x 240]` for the others. In `aft p2p run --join-lobby`, `/picture photo.png` sends one.
- Files go to one person, never to a room. The desktop app and `aft p2p run --join-lobby` send them to trusted peers, straight from computer to computer and encrypted: both forks, type, creator and dates, up to 1 TB. Nothing is sent before the other person clicks **Save**, and a transfer goes on after a lost connection. In the desktop app each file has its own window, which asks before it stops one that is not finished. They go to the Downloads folder (`/save Studio ~/Folder` in a terminal) and never replace or open anything. Claude uses `file` in `p2p_lobby_send`, and `p2p_lobby_file`. AfterTalk Chat on a classic Mac sends files to others with AfterTalk Chat in the same room, as long as both stay in it: **Send File...**, **Save File...** and **Stop File** in its **Chat** menu, or a file dropped on the text field. Folders need an archive. The protocols are in `docs/P2P_PROTOCOL.md` §11.9 and `docs/CLASSIC_CHAT_PROTOCOL.md` §7.
- The room keeps the last 500 lines while it is open, and shows them to people who join later.
- Everyone who can reach your AppleTalk network can join and read along: the rooms have no passwords and no encryption. Nobody else can use the name of the computer while its user is in the room. A Mac can send five messages at once, then one each second.
- People with AfterTalk or AfterTalk Chat see who is typing, in the room and in messages to one person, and who is idle (five minutes without mouse or keyboard). Both are live only and never saved. Nobody is told who types to the Lobby as a whole; in its messages to one person, only directly linked peers tell each other. `@nickname` mentions someone: bold for them, and an alert when the window isn't in front. In the browser and on Linux, idle counts input in AfterTalk's own windows only.
- The desktop app, the web demo and a new `daemon.json` open a room by default, under the Computer Name (`host_name` in the daemon). In AfterTalk, rename or stop it in **Settings → Chat**, see who is in it in **Chat Activity**, and join any room on the network in **Chooser → Chat**. The list shows how many people are in each room, except in rooms that a Mac hosts with GlobalTalk Chat, and this computer's own room has a computer icon. With Peer Sharing on, the same list has the **Lobby**, one room shared with your peers and their peers; **Settings → Chat** turns it off. In a regular AfterTalk room, double-click a person or choose **Message...** from their context menu. Each conversation lasts for the visit. These messages travel unencrypted over AppleTalk. GlobalTalk Chat clients and rooms lack this option. The context menu of the Lobby's list of people has the rest: **Trust...** makes someone else's computer a trusted peer once the person there agrees. **Message...** writes to one person who uses AfterTalk, encrypted so that only they can read it. **Get Info** shows a trusted peer's Peer ID, or a stranger's Lobby ID, to compare and copy, with the model, system and AppleTalk address of a vintage Mac where known. **Block** hides a computer, and **Settings → Chat** refuses messages from strangers and lists who is blocked.
- As a background service: `aft daemon init` adds the service `chat`. Change it with `aft daemon config add-service chat` and the settings `room`, `zone`, `socket` and, for one network only, `transport`. Claude can open a room with `service_start`, read it with the action `list_messages` and write in it with `send_message`, under the computer's name.

### AppleTalk Printing (`aft print`)

Discover classic AppleTalk printers (**LaserWriter**, **ImageWriter II**, **ImageWriter LQ**, **HP DeskWriter**, **EPSON Stylus**, **LaserWriter 300**, and **Color StyleWriter / GrayShare**), query live PAP status, print images and text to real vintage printers and PostScript/PDF to LaserWriters, or host multiple virtual AppleTalk printers simultaneously (supports EtherTalk, `--ltoudp`, `--serial-device` TashTalk, `--aurp`, and RFC 1179 `--lpr`):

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
aft print send photo.png --interface en0 --printer "Shared Printer:StyleWriterII"
aft print send letter.txt --interface en0 --printer "Shared Printer:LWSelect300"
aft print send photo.png --ltoudp --printer "Stylus COLOR 800" --type epson --color
aft print send report.txt --ltoudp --printer "Shared Stylus COLOR 880" --type sc880
aft print send report.txt --interface en0 --printer "BJC-4550 Server" --type bjc4550
aft print send photo.png --ltoudp --printer "Color StyleWriter 6500" --type csw6500 --color

# Run one or more virtual Classic AppleTalk printers simultaneously (PDF, PNG, Raw, or CUPS)
aft print serve --name "AfterTalk" \
  --type laserwriter,imagewriter,lq,deskwriter,stylewriter --green-bar \
  --output-dir ~/Desktop/Prints
aft print serve --ltoudp --type imagewriter --output-format png --green-bar
aft print serve --ltoudp --name "Virtual LaserWriter" --cups-printer My_Printer

# List local CUPS printer queues available for --cups-printer forwarding
aft print cups

# AirPrint / IPP 2.0 bridge — share discovered or targeted AppleTalk printers to iOS, iPadOS & macOS
aft print airprint --all --port 8631
aft print airprint --printer "LaserWriter IIg" --port 8631
aft print airprint --printer "Studio ImageWriter:ImageWriter" --color --port 8631
aft print airprint list --port 8631

# LaserWriter Utility over PAP (PostScript printer diagnostics, config, fonts & console)
aft print utility info --interface vmenet0 --printer "LaserWriter 16/600 PS"
aft print utility fonts --interface vmenet0 --printer "LaserWriter 16/600 PS"
aft print utility startup-page --interface vmenet0 --printer "LaserWriter 16/600 PS" --disable
aft print utility rename "Studio LaserWriter" --interface vmenet0 --printer "LaserWriter 16/600 PS"
aft print utility download-font Garamond.pfb --interface vmenet0 --printer "LaserWriter 16/600 PS" --destination ram
aft print utility exec "statusdict begin pagecount == end" --interface vmenet0 --printer "LaserWriter 16/600 PS"
aft print utility exec --interface vmenet0 --printer "LaserWriter 16/600 PS"   # interactive PostScript REPL
```

> **EPSON Printer Server on a classic Mac** — To share a Stylus COLOR 880 with the 6.40E driver, open Chooser, select SC 880, pick the modem port and enable **Setup → Share this Printer** without a password. Select the share in AfterTalk or use `sc880` for the CLI, MCP or AirPrint. The Mac advertises `EPSON Stylus COLOR 880` and pulls QuickDraw pages over ATP. Jobs use Letter and plain paper, with a maximum of 128 pages. Completion means the Mac received both forks. Check EPSON Monitor3 for printing errors. Tested on emulated Mac OS 9.0.4 without physical hardware.

> **Shared Canon BJC-4550 and BJC-2100** — A Mac with Canon's driver (BJC-4550 1.00B or BJC-2100 3.42) can share the printer: in the Chooser, select the printer's driver, pick the port, click **Share…**, then **Setup**. The Mac advertises `BJC-4550.Backgrounder` or `BJC-2100.Backgrounder` and takes QuickDraw pages over ADSP, which it prints with Canon's driver (`--type bjc4550` or `--type bjc2100`). AfterTalk sends text and pictures on US Letter, without `--color` in black dots at 360 dpi. If other jobs are in the Mac's queue, it waits for its turn. Completion means that the Mac has the job. The BJC-4550 was tested with emulated Macs on Mac OS 8.1, which list the job like one from another Mac. For the BJC-2100, AfterTalk's job was compared with one of Canon's own driver. Not tried with a real printer. AfterTalk can't pretend to be one.

> **EPSON Stylus scope:** Stylus printers with a LocalTalk card or behind a print server register as `EPSONLQ2` and take ESC/P 2 over PAP. AfterTalk prints to them in black or four inks at 360 dpi, but can't pretend to be one. Not tried with a real printer yet.

> **Color StyleWriter 6500 scope:** This printer is a renamed HP DeskJet with its own LocalTalk port. It registers as `ColorStyleWriter6000` and takes PCL 3 over PAP, so AfterTalk prints to it like to a DeskWriter, at 300 dpi (`--type csw6500`). Not tried with a real printer yet. The Color StyleWriter 4100 and 4500 register as `ColorStyleWriter4000` and work the same way (`--type csw4500`). Their pages use the same commands as those of Apple's own driver: black at 600 by 300 dpi, and four inks in color. The 4100 may hold a black cartridge instead of a color one, so the AirPrint Bridge offers both models in black only, until you turn color on (`--color`, or **Color** in Settings > Printing). Neither was tried with a real printer.

> **LaserWriter 300 scope:** The Personal LaserWriter LS and 300 and the LaserWriter Select 300 have no network port and no PostScript. A Mac can share them, as `LWSelect300`, and takes the same kind of print file as for a StyleWriter (`--type lw300`). AfterTalk sends text and pictures, in black dots at 300 dpi on US Letter. Tested with an emulated Mac: Apple's driver takes the job and starts to print it, exactly as with one from another Mac. It then waits for the printer, which is not emulated. Not tried with a real printer. AfterTalk can't pretend to be one.

> **Color StyleWriter / GrayShare scope:** Virtual Color StyleWriter / GrayShare runs over **ADSP** (`Printer Share` v1.1.3 12-opcode RPC `0x00..0x17`), advertises authentic spaceless NBP types (`ColorStyleWriter2400`, `StyleWriter1200`, `ColorStyleWriterPro`), receives print files with one QuickDraw picture per page, preserved losslessly as `.swraw` (both forks, one after the other), and renders diagnostic plain-text or PCL3 streams to PDF/PNG. AfterTalk can also print *to* a StyleWriter that a Mac shares with Printer Share: it sends the same kind of file, and the Mac prints it with its own driver. Text, images (PNG and PPM; JPEG, TIFF, GIF and BMP on macOS) and saved `.swraw` files can be sent, not PostScript or PDF (the AirPrint Bridge also takes PDF). Pages are US Letter. Without `--color`, pictures are sent as black dots at 360 dpi. A printer with a password is not supported yet. Tested with emulated Macs and a pretend printer: a shared `StyleWriter II` prints to the end; the Color StyleWriter 1500, 2500 and Pro drivers take the job and start on the first page. Not tried with a real StyleWriter. The Chooser and the AirPrint Bridge list every printer that has a driver in `PrinterDrivers` (`Sources/PAPProtocol/PrinterDriver.swift`).

In AfterTalk, discovered AppleTalk printers appear in **Chooser → Printers** with live status, file printing, and **LaserWriter Utility…** (diagnostics, startup page toggle, NBP printer rename, `.pfa`/`.pfb`/Classic Mac `LWFN` font downloader, and interactive PostScript Console). Simultaneous virtual printers (**LaserWriter**, **ImageWriter II**, **ImageWriter LQ**, **HP DeskWriter**, **Color StyleWriter**, and **LPR**) plus the ImageWriter green-bar paper option are configured in **Settings → Printing → Virtual Printers**, per-printer **Share via AirPrint** toggles (IPP 2.0 + Bonjour `_ipp._tcp` / `_universal._sub._ipp._tcp` with pure-Swift Apple URF & PWG-Raster decoding and zero CUPS dependency) are configured in **Settings → Printing → AirPrint Bridge**, and live virtual printer, AirPrint Bridge, & recent print job status are monitored in the dedicated **Printing Activity** window (accessible from the floating toolbar or **Settings → Printing → Activity…**). In MCP, the AirPrint bridge is managed via `service_start` (`kind: "airprint_bridge"`), `service_status`, `service_action` (`list_printers`, `list_jobs`), and `service_stop`.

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

# Bidirectional clipboard sync over Program Linking (Standard Additions 'Jons'/'gClp' & 'pClp', Core 'pcli' fallback)
aft ppc clipboard get --interface vmenet0 "Power Mac G4" --user eric --password-stdin
aft ppc clipboard get eppc://192.168.1.50:3031 --type pict --out /tmp/clip.png --user eric --password-stdin
aft ppc clipboard set --interface vmenet0 "Power Mac G4" "https://example.com" --user eric --password-stdin
aft ppc clipboard set eppc://192.168.1.50:3031 --file ./diagram.png --user eric --password-stdin

# Evaluate an AppleScript snippet against a remote Classic Mac (ADSP or eppc://)
aft ppc eval --interface vmenet0 --host "Power Mac G4" --user eric --password-stdin --event-log \
  'tell application "Finder" to get name of every disk'
aft ppc eval --host eppc://192.168.1.50:3031 --user eric --password-stdin --pretty \
  'tell application "Finder" to return {version:version, startup:name of startup disk}'

# Syntax-check or run an .applescript file (or '-' for stdin; supports --pretty / --no-pretty)
# --user and --password-stdin are for the Mac in --host; other Macs that a script names get a guest
# connection. Without --host they are for every Mac that the script names.
aft ppc eval --check-only 'tell application "Finder" to empty trash'
aft ppc run --interface vmenet0 --host "Power Mac G4" --user eric --password-stdin --pretty script.applescript
```

In AfterTalk, open **Chooser → Remote Control** (or **Network → Program Linking...** / the Toolbar Utilities menu) to browse `PPCToolBox` hosts and linkable applications, authenticate with Guest or Users & Groups, trigger remote actions, and browse decoded `GetAETE` scripting dictionaries. Open **Utilities ▾ → Script Editor...** (or **Network → Script Editor...** / the **Script Editor...** button inside **Program Linking**) to write, syntax-check, and run syntax-highlighted AppleScripts with live **Result** and **Event Log** output. AI agents connected to `AfterTalkMCP` (profile `remote`) can also invoke the `applescript_run` tool.

### AFP Client (`aft afp connect`)

For a TCP login, `aft afp connect --user` tries `--password-stdin`, then `AFTERTALK_PASSWORD`, then the desktop app's saved password for the exact host, port and username. If none is available, it prompts. Use `--guest` for guest access.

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

**Change password (`FPChangePassword` `0x24`, DHCAST128 / Randnum / Cleartext):**
```bash
# Standalone subcommand (supports normal and expired-password accounts)
AFTERTALK_PASSWORD="<old>" AFTERTALK_NEW_PASSWORD="<new>" \
  aft afp passwd --host 192.168.1.100 --user <username>
# Add --allow-cleartext-password if the server accepts passwords only unencrypted

# Or inside an interactive `aft afp connect` REPL session:
# afp:/Macintosh HD> passwd
```

**Recursive multi-layer local unpack-and-upload (`aft afp unpack`):**
```bash
# Dry-run / inspect nested layers (.hqx -> .bin -> .sit -> .zip -> .dsk/.img/.smi) locally
aft afp unpack ~/Downloads/Marathon.img.sit.hqx --dry-run

# Extract all nested layers to a local directory preserving forks & FinderInfo
aft afp unpack ~/Downloads/Marathon.img.sit.hqx --output-dir ./unpacked

# Unpack all layers on the modern host CPU and upload directly onto a vintage Mac AFP volume
AFTERTALK_PASSWORD="<password>" aft afp unpack ~/Downloads/Marathon.img.sit.hqx "/Games" \
  --host 192.168.1.100 --user <username> --volume "Macintosh HD"

# Configurable guards: --max-depth (default 4), --max-size-mb (default 256 in total and 128 for one file; a value
# applies to both), --max-files (default 4096),
# --no-disk-images, --no-zip, --strict-depth, --no-wrap
```

AFP login greetings, live server broadcast messages, and server shutdown countdown warnings (`FPGetSrvrMsg` and ASP/DSI Attention) are emitted cleanly to `stderr` so `stdout` stays script-safe when piping or running `--command`.

### AFP Server (`aft afp serve`)

Without a network option, the server is on every AppleTalk network of the computer: each Ethernet network and LocalTalk over UDP, also those you connect later. `--interface`, `--ltoudp`, `--serial-device` or `--transport` picks one. The desktop app always uses every network. On macOS, EtherTalk requires access to a BPF device through the helper or suitable local permissions.

Share local directories (`--volume local_path:VolumeName`), live **read-only classic Mac disk images** (`--image path[:VolumeName]` for `.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, Disk Copy 4.2, and Disk Copy 6.x NDIF), and **bridged remote AFP-over-TCP (DSI) volumes** (`--proxy-volume afp://[user@]host[:port]/VolumeName[?name=DisplayName&ro=1]`, with the password in `AFTERTALK_PROXY_PASSWORD`, or `AFTERTALK_PROXY_PASSWORD_2` for the second one, and so on) over native EtherTalk, LToUDP, AFP-over-TCP (DSI, port 548), or **AppleTalk + TCP/IP simultaneously**. Bridged remote AFP volumes (`RemoteAFPProxyVolume`) connect directly to upstream TCP-only AFP servers (Mac OS X 10.6+, Netatalk, NAS) with **zero host OS mounting**, preserving both data and resource forks, 32-byte FinderInfo, timestamps, and node IDs, with transparent upstream TCP reconnect recovery. Disk image volumes preserve HFS CNIDs, data & resource forks, 32-byte FinderInfo, creation/modification/backup dates, and blessed System Folder metadata, advertise `kReadOnly`, reject writes with `kFPVolLocked` (`-5031`, or `kFPAccessDenied` `-5000` on AFP 1.1), and support `FPCatSearch` / `FPCatSearchExt`:

```bash
# Every AppleTalk network
aft afp serve \
  --name "AfterTalk" --volume /path/to/share:Share

# Serve classic Mac OS install CDs, floppy images, and BlueSCSI .hda images directly as read-only AFP volumes
aft afp serve --tcp \
  --name "AfterTalk" \
  --volume /path/to/share:Share \
  --image ~/Images/MacOS922.iso \
  --image ~/Images/DiskTools.dsk:"Disk Tools" \
  --image ~/Images/GamesHD.hda

# Bridge an AFP-over-TCP-only server (e.g. Mac OS X 10.6 Snow Leopard or Netatalk NAS) to Classic Macs
# over AppleTalk with zero host OS mounting (supports Guest, Cleartext, Randnum, DHCAST128, and DHX2 upstream)
AFTERTALK_PROXY_PASSWORD="<password>" aft afp serve \
  --name "Snow Leopard Bridge" \
  --proxy-volume "afp://alex@192.168.1.50/Macintosh%20HD?name=Snow+Leopard+HD" \
  --proxy-volume "afp://192.168.1.20/Archive?name=NAS+Archive&ro=1"

# AppleTalk + TCP/IP (port 548) simultaneously (Classic Macs auto-upgrade to TCP/IP)
aft afp serve --tcp \
  --name "AfterTalk" --volume /path/to/share:Share

# TCP/IP (DSI) only (zero elevated privileges, advertises _afpovertcp._tcp via Bonjour on macOS)
aft afp serve --tcp-only --tcp-port 548 \
  --name "AfterTalk" --volume /path/to/share:Share

# Native Time Machine AFP backup target for Mac OS X 10.5–10.7 (advertises _adisk._tcp + _afpovertcp._tcp,
# enforces optional --quota-mb size cap via FPGetVolParms / kFPDiskFull, and commits FPSyncDir / FPSyncFork)
AFTERTALK_SERVER_PASSWORD="<password>" aft afp serve --tcp-only --time-machine --quota-mb 512000 \
  --name "AfterTalk Time Capsule" --volume /path/to/backups:"Time Machine Backups" \
  --auth-user backup --no-guest

# Zero-privilege LToUDP (239.192.76.84:1954)
aft afp serve --ltoudp --name "AfterTalk" --volume /path/to/share:Share

# Native TashTalk USB LocalTalk (1 Mbps UART + RTS/CTS; use `--serial-device auto` for the only USB serial port)
aft afp serve --transport tashtalk --serial-device auto \
  --name "AfterTalk" --volume /path/to/share:Share

# Real-hardware interop quirk guards: System 7 / Mac OS 8–9 2 GB or 4 GB free-space cap,
# strict per-transport UAM policy (classic UAMs on AppleTalk, DHX2-only on TCP/IP),
# MacJapanese Shift-JIS script encoding, NFC/NFD normalization, and Fix-a-Fork Type/Creator restoration
AFTERTALK_SERVER_PASSWORD="<password>" aft afp serve --tcp --name "Retro Studio" \
  --auth-user alex \
  --legacy-volume-cap 2gb --uam-policy strict-tcp \
  --mac-encoding shift-jis --unicode-normalization nfc --fix-a-fork \
  --volume /path/to/share:Share
```

In AfterTalk, manage shared volumes in **Settings → AppleShare → Shared Volumes** using the consolidated **Add…** menu (**Folder…**, **Disk Image…**, or **Remote AFP Server…**, which offers a picker of compatible TCP **Saved Servers** alongside **Add New Server…** with Keychain password storage); over MCP, pass `proxy_volumes` to `service_start(kind: "afp_server")` or call `service_action(action: "add_volume", params: { kind: "remote_afp", ... })`.

Real-hardware AFP & AppleTalk quirk guards built into `aft afp serve` and `aft router`:
- **Legacy free-space caps (`--legacy-volume-cap <none|2gb|4gb>`):** Caps both 32-bit and 64-bit `FPGetVolParms` / `FPOpenVol` space fields to 2 GiB − 1 (System 7) or 4 GiB − 4 KiB (System 7.5–Mac OS 9 / AppleShare 3.7.4), alongside automatic AppleShare 3.7.4 ASP single-packet `<= 578B` `FPGetSrvrInfo` framing and `volumeIconOffset >= 0x2A` `ICN#` safety.
- **Per-transport UAM policies (`--uam-policy <uniform|all|strict-tcp|modern-tcp>`, `--appletalk-uams`, `--tcp-uams`):** Allow Guest / Cleartext / 2-Way Randnum on LocalTalk and EtherTalk while enforcing `DHX2` on TCP/IP. The default, `uniform`, offers every method on AppleTalk and every method except Cleartext on TCP/IP; `all` or `--tcp-uams` offers Cleartext there too.
- **Guest access:** Guests may open shares but not change them. `--guest-write` lets them write; `--no-guest` turns guests away.
- **Names that start with a period:** Hidden host files (`.git`, `.env`) are not shared. A file that a Mac calls `.Notes` is saved on the host as `:2eNotes` (Finder shows `/2eNotes`) and keeps its name for Macs. A folder shared from a browser uses `%2eNotes`, and codes for the other characters that Chromium refuses there (`/`, `*`, `?`, control characters).
- **Resource forks on Linux:** Kept with FinderInfo (Type, Creator, icon position) in AppleDouble `._name` files beside each file. Bare `._name` resource forks written by earlier versions are read as they are and converted when next opened for writing.
- **What survives a restart:** File and folder IDs (so aliases on client Macs keep working), locked and other AFP attributes, backup dates, creation dates (on Linux, which cannot store them itself), ProDOS info, Finder comments and the Desktop database are saved per shared folder in `~/Library/Application Support/AfterTalk/Shared Folders` on macOS and `$XDG_DATA_HOME/aftertalk/shared-folders` (default `~/.local/share/aftertalk/shared-folders`) on Linux, readable only by you. The desktop app, `aft afp serve`, `aft p2p` and the daemon share it. Changes are written within a few seconds, for very large folders within half a minute; after a crash an ID is never given to another file. They are kept in memory only, with a warning in the log, when another process already serves the same folder. When that directory lies inside the shared folder (for example when you share your whole home folder), Macs do not see it and cannot rename or move the folders around it. An item replaced by another program while the server was stopped gets a new ID and keeps its comment.
- **Long filename & script safety (`--mac-encoding <macroman|shift-jis>`, `--unicode-normalization <nfc|nfd|preserve>`, `--fix-a-fork`):** Deterministically CNID-mangles host filenames on AFP 2.x that are longer than 31 bytes or have characters the Mac encoding lacks, and preserves the full >31-char host filename across Finder `FPMoveAndRename` drag-moves; supports Shift-JIS trail-byte-safe folding/truncation and optional automatic Type/Creator restoration without overwriting existing FinderInfo.
- **L2/DDP Wire Doctor & TashTalk guards:** Tolerates BlueSCSI Wi-Fi DaynaPORT 4-byte-padded 802.3 LLC lengths by slicing against the inner DDP length, drops bogus Linux 6.9+ `0.0` source datagrams, uses Extended/Long DDP for LocalTalk NBP lookups targeting ImageWriter LocalTalk cards, bootstraps non-seed Ethernet router ports via ZIP `GetNetInfo`, and recovers TashTalk USB hotplug disconnects cleanly.

### Scheduled Incremental AFP Backups (`aft afp backup`)

Protect aging vintage Mac SCSI drives with automated incremental AFP pull-backups into timestamped local snapshot directories (`<dest>/<YYYY-MM-DD_HHMMSS>/<VolumeName>/` + `manifest.json` + `latest` symlink). Unchanged files (matching AFP modification timestamp, data/resource fork lengths, and 32-byte FinderInfo against the previous snapshot manifest) are hard-linked (including companion `._` AppleDouble sidecars on Linux), while new or modified files preserve 100% of data forks, resource forks, 32-byte FinderInfo, Type/Creator codes, and creation/modification dates:

```bash
# One-shot incremental backup over TCP/IP (ideal for cron)
aft afp backup --host 192.168.1.54 --user alex --password-stdin \
  --volume "Macintosh HD" --dest ~/VintageBackups/PowerMacG4 --keep 14

# Dry-run change summary over EtherTalk without modifying disk
aft afp backup --transport ethertalk --interface en0 --host 65280.88.250 \
  --guest --volume "Macintosh HD" --dest ~/VintageBackups/Quadra800 --dry-run

# Continuous foreground scheduler daemon (hourly, daily, or weekly) for Raspberry Pi / systemd
AFTERTALK_PASSWORD="secret" aft afp backup --host 192.168.1.54 --user alex \
  --volume "Macintosh HD" --dest /srv/backups/g4 --schedule daily --keep 30

# List existing snapshots and check overdue health (supports --json and --overdue-hours)
aft afp backup --dest ~/VintageBackups/Quadra800 --list-snapshots --overdue-hours 36
```

`--keep` counts the snapshots of one job; other jobs in the same destination keep theirs. A run during which the connection breaks is recorded as failed, contains the earlier copies of the files it did not reach, and never removes a complete snapshot. When all kept snapshots have less than a tenth of the files of an older one, that one stays too. A scheduled job that fails is tried again after 1 minute, then after longer pauses up to 1 hour. After a scheduled job has succeeded once, a missing or empty destination folder is an error, because its disk is probably not connected. One backup, like one folder download, covers at most 500,000 files and folders; back up larger disks folder by folder. A server that accepts only unencrypted passwords is refused unless the job sets `uam` to `cleartext`. A backup whose date is in the future, because the clock was wrong, does not count as the last one.

In the AfterTalk desktop app, configure vintage Mac backup targets and schedules under **Settings → Backups** and monitor live progress, snapshot history, and overdue warnings in **Backup Activity**. Over MCP, manage scheduled backups through `service_start(kind: "backup")`, `service_status`, and `service_action` (`list_jobs`, `add_job`, `remove_job`, `run_now`, `cancel`, `list_snapshots`, `refresh`).
### Classic Mac NetBoot Server (`aft netboot`)

Boot New World ROM PowerPC Macs (iMac G3, B&W G3, Power Mac G4, iBook, PowerBook G3/G4) diskless over Ethernet (hold `N` at startup) using ProxyDHCP Apple BSDP (`AAPLBSDPC`), read-only TFTP (`Mac OS ROM`), and AfterTalk's integrated `AFPServer` over TCP/DSI, **and** diskless-boot Apple IIgs (ROM 01/03) and Apple IIe Workstation Card / Mac LC //e Card machines via the `a2boot` AppleTalk NBP/ATP responder (`Apple //gs`, `Apple //e Boot`, `ProDOS16 Image`) paired with AfterTalk's AppleTalk AFP 1.1/2.0 server (`ProDOS Info` + `HasConfigInfo`):

```bash
# List discovered PowerPC .nbi / Mac OS ROM sets and Apple II a2boot files
aft netboot list --images-dir ~/NetBoot

# Inspect per-client writable PowerPC NetBoot shadow images
aft netboot shadows --clients-dir ~/NetBoot/NetBootClients

# Start PowerPC ProxyDHCP BSDP (UDP 67, yiaddr=0.0.0.0) + TFTP (UDP 69) + AFP-over-TCP (548)
# (Use sudo on macOS/Linux to bind privileged ports 67 and 69)
sudo aft netboot serve --images-dir ~/NetBoot

# Start standalone Apple IIgs / Apple IIe diskless NetBoot (a2boot ATP socket 3 + AppleTalk AFP 1.1/2.0)
# Runs on every AppleTalk network, without binding UDP 67/69. Name a TashTalk adapter to use it.
aft netboot serve --apple2 --boot-dir ~/NetBoot/a2boot
aft netboot serve --apple2 --boot-dir ~/NetBoot/a2boot \
  --interface tashtalk:/dev/cu.usbserial-FT1234 \
  --a2-volume-dir ~/NetBoot/a2boot/A2FILES \
  --a2-volume-name A2BOOT

# Optional: run PowerPC NetBoot + NetBoot 1.0 BOOTP (macnc) + Apple II a2boot simultaneously
sudo aft netboot serve --images-dir ~/NetBoot \
  --enable-netboot1 \
  --reservation 00:05:02:8a:14:c2=192.168.1.241 \
  --netboot1-range 192.168.1.240-192.168.1.249 \
  --netboot1-mask 255.255.255.0 \
  --apple2 --boot-dir ~/NetBoot/a2boot
```

**PowerPC client isolation.** The integrated AFP server gives every PowerPC Mac its own AFP account (`netboot-<mac>`, with a random 8-character password kept owner-only in `client-<mac>/.afp-login`) and its own writable volume (`NetBootClients-<mac>`, rooted at that Mac's `client-<mac>` folder). BSDP sends each login only in the reply to that MAC address (DHCP tags 232/233), and one Mac's login cannot open another Mac's volume. The read-only `NetBootImages` volume and TFTP never show the clients folder. BSDP cannot prove a MAC address, so a device on the LAN that copies a Mac's MAC address still gets that one Mac's shadow image. To let only known Macs start up, list them with `--allow-mac AA:BB:CC:DD:EE:FF` (repeatable; daemon: `allowed_macs`). `--afp-user` and its password apply only when the shadow images are on another AFP server (`--no-afp`).

In AfterTalk, open **Settings → NetBoot** (or **Network → NetBoot Settings...**) to configure **PowerPC Macs** (`.nbi` / `Mac OS ROM` images and optional NetBoot 1.0 BOOTP reservations) and **Apple IIgs / IIe** (`a2boot` Stage 0–2 boot files and paired AFP 1.1/2.0 ProDOS/GS/OS startup volume), and open **NetBoot Activity** (**Network → NetBoot Activity...** or **Activity...** in the Settings header) to monitor live BSDP, NetBoot 1.0, TFTP, `a2boot`, and AFP boot events.

### Classic Mac Archives, Disk Images & Resources (`aft mac`)

Inspect, encode, decode, and extract Classic Mac files, archives (`.bin`, `.hqx`, `.sit`), HFS disk images (`.dsk`, `.img`, `.smi`), resource forks, and icons directly from the command line:

```bash
# Inspect format, Type/Creator, fork sizes, or archive/disk-image contents
aft mac inspect ClassicApp.sit

# Encode a local file to MacBinary (I/II/III), BinHex 4.0, or lossless macOS .zip (__MACOSX AppleDouble)
aft mac encode SimpleText --output SimpleText.bin --format macbinary --macbinary-version 3
aft mac encode SimpleText --output SimpleText.hqx --format binhex
aft mac encode SimpleText --output SimpleText.zip --format maczip

# Decode MacBinary / BinHex or extract a StuffIt / Mac .zip archive preserving forks & FinderInfo.
# Files that are already in the folder stay: a new one with the same name becomes "Read Me 2".
aft mac decode ClassicApp.sit --output-dir ./extracted
aft mac decode ClassicApp.zip --output-dir ./extracted
aft mac decode Games.dsk --output-dir ./extracted
# Peel all nested layers recursively (e.g., .img inside .sit inside .bin inside .hqx). --max-size-mb allows more than
# 128 MiB for one file. The command fails if a part of the archive could not be unpacked.
aft mac decode ClassicApp.img.sit.bin.hqx --recursive --max-depth 4 --output-dir ./extracted

# Browse and extract files from Classic HFS disk images (.dsk/.img/.smi)
aft mac diskimage list System75.dsk
aft mac diskimage extract System75.dsk "System Folder/SimpleText" --output ./SimpleText

# List, decode, disassemble, or export Classic Mac resources (DLOG/DITL, ALRT, WIND, MENU/MBAR,
# CURS/crsr, PAT /ppat, cicn/ICN#/icl8/icl4/ics8, NFNT/FONT, clut/pltt, vers, STR /STR#,
# BNDL/FREF, SIZE, cfrg, CODE/DRVR/WDEF/CDEF/MDEF/LDEF/INIT/cdev, PICT, snd , styl, TEXT)
aft mac resources SimpleText.bin
aft mac resources SimpleText.bin --type DLOG --id 128
aft mac resources SimpleText.bin --type vers --id 1
aft mac resources SimpleText.bin --type CURS --id 128 --export cursor.png
aft mac resources SimpleText.bin --type "snd " --id 128 --export chime.wav
aft mac resources SimpleText.bin --type CODE --id 1 --disasm --export main.s

# Disassemble Motorola 68000 code resources (CODE 0 Jump Table, CODE segments, DRVR, WDEF/CDEF/INIT/cdev)
# with Classic Mac A-line Toolbox & OS trap annotations
aft mac disasm SimpleText.bin
aft mac disasm SimpleText.bin --type CODE --id 1 --max-instructions 2000 --output main.s

# Export Classic Mac family icons as PNG
aft mac icon SimpleText.bin --size 32 --output icon.png

# Inspect & export MacPaint ('PNTG') bitmaps and HyperCard 1.x/2.x ('STAK') stacks (cards & HyperTalk scripts)
aft mac macpaint Sketch.pntg --output sketch.png
aft mac hypercard Home.stak --card 1 --export-png home-card-1.png --export-scripts home-scripts.txt --no-overlays
aft mac hypercard Home.stak --scripts
```

### Headless Daemon & Remote Management (`aft daemon`)

`AfterTalkDaemon` unifies multi-service supervision, versioned `daemon.json` persistence, cross-platform encrypted credential storage (`EncryptedFileCredentialStore`, ChaCha20-Poly1305 AEAD RFC 8439, key file or PBKDF2-HMAC-SHA256 passphrase RFC 8018, atomic `0600` file permissions), and encrypted remote control across the native desktop app, static Browser Admin GUI (`/admin/`), CLI, and MCP (`aft mcp --remote`):

- **Wire Protocol (Two Binary Planes, Zero Base64):**
  - **Plane 1 (`0x01`):** Deterministic RFC 8949 **CBOR** typed envelopes (`DaemonRequest`, `DaemonResponse`, `DaemonEvent`) over WebRTC ordered/reliable `"admin"` DataChannel (alongside untouched `"ddp"` & `"ctrl"`) or direct LAN RFC 6455 WebSocket `/ws`.
  - **Plane 2 (`0x02`):** Credit-windowed multiplexed binary tunnels (`[0x02][u32 BE channelID][u8 opcode][payload]`, 256 KiB window, 32 KiB chunks, at most 1 MiB ahead of the reader, at most 4 MCP channels per connection) supporting:
    - `mcp` (standard MCP JSON-RPC 2.0 via `aft mcp --remote` / `--pair`)
    - `file_upload` / `file_download` (streaming bidirectional transfers with incremental SHA-256 verification and `allowed_browse_roots` sandboxing)
    - `afp` (CBOR `TunneledAFPTransport` preserving `AFPError.afpError(code:payload:)`, plus `mode: "raw_dsi"` for `RemoteAFPMountForwarder` local Finder FSKit / Linux FUSE 3 loopback mounting)
    - `ddp` (`TunneledAppleTalkDatagramIO` for NBP, AEP, PAP / LaserWriter Utility)
    - `timbuktu` (`TunneledTimbuktuTransportProvider` & `TunneledTimbuktuStreamTransport`)
    - `eppc` (`TunneledEPPCByteStream` for Program Linking TCP 3031)
    - `ana_udp` (`TunneledANADatagramTransport` for ANA UDP 3283 + audio)
    - `packet_monitor` (`TunneledPacketMonitorStream` batched CBOR packet streaming)
- **Single-Key Pairing (`aftadmin1…` / `aftertalk://admin/…`):** Encodes `daemonPeerID` + 256-bit `oneTimeSecret`. The daemon persists only `SHA256(oneTimeSecret)` + role (`admin` or `read_only`), verifies constant-time HMAC-SHA256 + hybrid signature, burns the invite immediately on use, and records the client's persistent `aft1…` ID in `authorized_admins`. The secret is never sent. Every connection starts with handshake version 3 ([`P2P_PROTOCOL.md`](P2P_PROTOCOL.md), Section 10): the daemon proves its keys first, and everything after that is encrypted independently of WebRTC or TLS; older clients and daemons are refused. One key can have 16 sessions open at once (8 over P2P), and a quarter of all places is kept for the `admin` role.
- **Roles:** `read_only` sessions get no AFP, DDP, Timbuktu, Program Linking, ANA or Packet Monitor tunnels, and see and download files only below configured `allowed_browse_roots`. Their tunnelled MCP session has no tools that connect to other computers or show captured packets (`talk_sniff`, `talk_packets`). Tools of a tunnelled MCP session follow the same folders for local files; without configured folders an `admin` session gets the home folder of the daemon's user. The daemon's own configuration, keys and passwords are never listed, read or changed this way, whatever the role. Revoking a key ends its open sessions. Turning Remote Management off (`remote_management.enabled`) ends all of them, and the `--listen` port then accepts none.
- **AFP service options:** `guest_write` (default `false`, server-wide or per volume), `allow_cleartext_password` (default `false`, on a bridged AFP volume), `p2p_audience` (per volume: `local_only`, `trusted_ro`, `trusted_rw` or `public_ro`; default `local_only`), which peers may open it while the `p2p` service runs. Printers of `print_server` are open to peers with the Printing permission; `"transport": {"type": "p2p"}` offers them on the links to peers instead of a local AppleTalk network, for a computer without access to one. LPR (`enable_lpr`, off by default) is separate and takes jobs from the local TCP/IP network. A configured user without a password is an error.
- **Which settings `aft daemon` uses:** `--config`, else `AFTERTALK_DAEMON_CONFIG`, else the user's own `daemon.json`. On Linux, if the user has none and `/etc/aftertalk` exists, the settings of the installed daemon, `/etc/aftertalk/daemon.json`, whose status is in `/run/aftertalk/daemon-status.json`. Only root and the user `aftertalk` may read them. Files that root writes there stay with the daemon's user.
- **Services that cannot start:** With `auto_restart` (default `true`), the daemon tries again after 5 s, doubling the delay up to 5 minutes, unless the settings are wrong. A dial-in service with a `router_service_id` joins that router whenever it runs and follows it through restarts; an unknown ID is an error.
- **Direct LAN HTTPS/WSS Connections (`--listen`):** Serves `/ws` (identical CBOR + binary tunnel frames), `/healthz`, and optional static Browser Admin GUI assets (`/admin/`) over TLS with persistent pure-Swift RFC 5280 self-signed X.509 v3 ECDSA P-384 certificates (`--tls-mode auto|custom|proxy`) and SHA-256 fingerprint pinning. Every `aft daemon remote` command, and `aft mcp --remote-endpoint`, takes either this listener's address (`wss://host:port/ws` with `--tls-fingerprint`) or plain `host:port` for a daemon started with `--admin-port`. Without an endpoint they connect through the peer relays. The daemon uses those only while Remote Management is on and somebody has an admin key or an unexpired invite, and notices a new invite within 2 seconds.

```bash
# Initialize daemon.json (with a chat room) and 0600 encrypted vault, store a secret, add a service, and run
aft daemon init --host-name "Studio Pi" --interface eth0
printf 'secret\n' | aft daemon config set-secret afp.admin --value-stdin
aft daemon config add-service afp_server --config-json '{"server_name":"Studio Pi","enable_tcp":true,"tcp_port":548,"allow_guest":true,"volumes":[{"local_path":"/srv/vintage","name":"Vintage"}]}'
aft daemon run --listen 0.0.0.0:8749 --tls-mode auto

# Manage single-use invites and paired admin keys
aft daemon invite --role admin --label "MacBook Pro"
aft daemon keys list
aft daemon keys revoke <peer-id-or-fingerprint>

# Remote CLI operations, MCP tunneling, and local AFP mount forwarding
# (asks for the single-use key, or reads it from AFTERTALK_ADMIN_KEY: other users see a command's arguments)
aft daemon remote pair --endpoint wss://192.168.1.50:8749/ws --tls-fingerprint AA:BB:... --identity-path ~/.config/aftertalk/client-id.json
aft daemon remote ws-status wss://192.168.1.50:8749/ws --peer aft1... --tls-fingerprint AA:BB:... --identity-path ~/.config/aftertalk/client-id.json
aft daemon remote upload ./MacOS9.iso /srv/vintage/MacOS9.iso --peer aft1... --endpoint wss://192.168.1.50:8749/ws --tls-fingerprint AA:BB:... --identity-path ~/.config/aftertalk/client-id.json
aft daemon remote mount-proxy --peer aft1... --endpoint wss://192.168.1.50:8749/ws --tls-fingerprint AA:BB:... --identity-path ~/.config/aftertalk/client-id.json --volume "Vintage"
aft mcp --remote aft1... --remote-endpoint wss://192.168.1.50:8749/ws --tls-fingerprint AA:BB:... --identity-path ~/.config/aftertalk/client-id.json
```

In the desktop app, use **Switch Host → Add → Direct LAN Connection** with the daemon's `wss://` URL and a single-use Admin Key. Check the certificate fingerprint against the daemon before trusting it. The app saves the paired identity and certificate pin. Connecting to that saved host verifies access again. Desktop service controls still operate locally. Use the browser admin page or `aft daemon remote` to manage the daemon. The admin page lists the services of `daemon.json` and starts, stops and restarts them until the daemon restarts; settings are changed on the host.

Reference `systemd`, `launchd`, Docker (`Dockerfile` / `docker-compose.yml`), and turnkey Raspberry Pi installer / `.deb` appliance scripts live in [`deploy/`](../deploy/). Releases publish the Docker image as `ghcr.io/codebutler/aftertalk` (`linux/amd64` and `linux/arm64`), which the Compose file uses. The Docker setup keeps the settings, passwords and the daemon's own identity on the volume `aftertalk_config`, and trusted peers, the identity for peers and the file IDs of shared folders on `aftertalk_state`. Back up both: a new container with them is the same computer to its peers. When deploying a macOS SwiftPM build, install its matching Sentry framework beside `aft` as described in the [launchd instructions](../deploy/README.md#macos-launchd).

### Software Updates (`aft update`)

Check whether a newer AfterTalk release is available against `latest.json` and print channel-appropriate upgrade instructions:

```bash
# Check for updates using the auto-detected install channel
aft update

# Machine-readable JSON report (also exposed via the `app_update_check` MCP tool)
aft update --json

# Test against a specific channel or local manifest file
aft update --channel debian-apt --manifest-url file:///tmp/latest.json --current-version 1.2.0
```

Set `AFTERTALK_NO_UPDATE_CHECK=1` to disable all update checks (both CLI and desktop app), or `AFTERTALK_INSTALL_CHANNEL=<channel>` (`macos-dmg`, `mac-app-store`, `debian-apt`, `arch-aur`, `linux-appimage`, `docker`, `source-build`) to override channel detection.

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

If a program still uses the volume when `aft afp mount` is stopped, the volume is detached (`fusermount3 -uz`). A name that the vintage Mac can't store (for example Japanese on a MacRoman server) is refused with `EILSEQ`, and files over 2 GB need a server with AFP 3.0 or later. `fsync` waits until the server has written the file to its disk.

In AfterTalk on Linux, open **Settings → Mounted Volumes** to inspect `/dev/fuse` and `fusermount3` availability, configure the default mount base directory (default `~/AfterTalk`), and open (`xdg-open`) or unmount active `fuse.aftertalk` mounts.

### Interactive REPL Commands

When connected to an AFP server, the following commands are available:

| Command | Description |
|---------|-------------|
| `ls [-a] [-l] [-U] [path]` | List directory (`-a` show hidden, `-l` detailed, `-U` creation time) |
| `cd [path]` | Change directory |
| `cat <file>` | Display file contents |
| `get [--zip] <remote> [local]` | Download file/directory (or export as lossless Mac `.zip` with `--zip`) |
| `put [--unzip] <local> [remote]` | Upload file (or unpack lossless Mac `.zip` onto the volume with `--unzip`) |
| `mkdir <path>` | Create directory |
| `rm <path>` | Delete file/directory |
| `mv <source> <target>` | Rename/move |
| `stat <path>` | Show file statistics |
| `size <path>` | Show file or directory size |
| `df` | Show volume capacity/usage |
| `settype <file> <type> <creator>` | Set Mac file type/creator |
| `detecttype [-a] <file>` | Detect type/creator of a remote file (`-a` applies it) |
| `ldetecttype [-a] <local-file>` | Detect type/creator of a local file (`-a` writes xattr) |
| `resdump <file> [type] [id]` | Display resource fork |
| `dtdb <creator> [type]` | Inspect Desktop Database entries |
| `passwd [-u user] [--uam ...]` | Change AFP user password (`FPChangePassword`) |

In a path, `/` separates folders. For a `/` that is part of a Mac name, type `:`, which no Mac name contains: `get "Reports/May 1:2"` downloads the file `May 1/2` in the folder `Reports`. Files are saved under the same spelling on your computer.

## Channel-Aware Auto-Updates & Release Automation

AfterTalk adapts its update behavior to the distribution channel from which it was installed (`InstallChannel` in `Sources/AfterTalkClient/Update/`):

| Channel (`AFTERTALK_INSTALL_CHANNEL`) | Detection | Update Mechanism |
|---|---|---|
| `macos-dmg` | Packaged `AfterTalk.app` without `_MASReceipt` (notarized DMG or Homebrew Cask) | **Sparkle 2** (`SPUStandardUpdaterController`) reading EdDSA-signed `appcast.xml` from AfterTalk's Cloudflare R2 host (`https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/appcast.xml`), with automatic fallback to `latest.json` when EdDSA keys are not configured |
| `mac-app-store` | Compile-time `-D AFTERTALK_MAC_APP_STORE` (Xcode `AfterTalkMAS` scheme or `AFTERTALK_MAC_APP_STORE=1 swift build`) or `Contents/_MASReceipt/receipt` | Managed exclusively by the Mac App Store — **zero Sparkle linkage**, **Check for Updates…** menu item omitted, and Settings update controls omitted |
| `debian-apt` | `/var/lib/dpkg/info/aftertalk*.list` or baked `share/aftertalk/build-info.json` | Platinum Software Update dialog & `aft update` guiding `sudo apt update && sudo apt upgrade` (plus `.deb` fallback). For the self-built `aftertalk-daemon` package, the commands that build and install it again |
| `arch-aur` | `/var/lib/pacman/local/aftertalk*` or baked `share/aftertalk/build-info.json` | Platinum Software Update dialog & `aft update` guiding `sudo pacman -Syu` against AfterTalk's self-hosted Pacman repository |
| `linux-appimage` | `$APPIMAGE` environment variable or baked `build-info.json` | AppImageUpdate `.zsync` delta (`appimageupdatetool`) or direct `.AppImage` download |
| `docker` | Baked `build-info.json` in the published image | `docker compose pull && docker compose up -d`, or `docker pull ghcr.io/codebutler/aftertalk` |
| `source-build` | Local `swift build`, extracted tarball, or unmanaged binary | GitHub Releases page & `git pull && swift build -c release` |

By default, `aft update` and the Platinum Update dialog read `https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/latest.json` (with automatic fallback to `https://github.com/codebutler/AfterTalk/releases/latest/download/latest.json`). Swapping to a custom domain later is a one-line constant change in `UpdateManifest.packageRepositoryBaseURL`.

### Sparkle 2 EdDSA Setup (macOS DMG)

1. Generate an Ed25519 key pair once using Sparkle's `generate_keys` tool (bundled in `.build/artifacts/sparkle/Sparkle/bin/generate_keys` after `swift package resolve`).
2. Add two GitHub Actions repository secrets:
   - `SPARKLE_PUBLIC_ED_KEY` — base64 public key stamped into `Info.plist` (`SUPublicEDKey`) by `scripts/package-macos.sh --sparkle-public-key` / `project.yml`.
   - `SPARKLE_PRIVATE_ED_KEY` — base64 private key passed on stdin to `sign_update --ed-key-file -` in `.github/workflows/release.yml` to sign `AfterTalk-<version>-macOS.dmg` and emit `appcast.xml`.
3. When `SPARKLE_PRIVATE_ED_KEY` is not yet configured, tagged releases still succeed and publish `latest.json` without breaking CI; once configured, `appcast.xml` is automatically published to both GitHub Releases and Cloudflare R2 (`https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/appcast.xml`, 5-minute cache TTL).
4. To build a Mac App Store–clean binary with zero Sparkle linkage:
   - Xcode: `xcodegen generate && xcodebuild -project AfterTalk.xcodeproj -scheme AfterTalkMAS -configuration Release build`
   - SwiftPM: `AFTERTALK_MAC_APP_STORE=1 swift build -c release`

### Homebrew Tap (`codebutler/homebrew-tap`)

Install on macOS 26+ (Apple Silicon & Intel) with Homebrew:

```bash
brew install --cask codebutler/tap/aftertalk
```

Stable tagged releases automatically update [`codebutler/homebrew-tap`](https://github.com/codebutler/homebrew-tap) (`Casks/aftertalk.rb`) via the optional `homebrew-cask` job in `.github/workflows/release.yml` when the `HOMEBREW_TAP_TOKEN` secret is configured. Because the notarized macOS DMG embeds Sparkle 2, the cask declares `auto_updates true` so `brew upgrade` does not fight Sparkle's in-app updates:

```ruby
cask "aftertalk" do
  version "1.0.1"
  sha256 "..."

  url "https://github.com/codebutler/AfterTalk/releases/download/v#{version}/AfterTalk-#{version}-macOS.dmg"
  name "AfterTalk"
  desc "Connect vintage Macintosh computers with modern macOS and Linux"
  homepage "https://codebutler.github.io/AfterTalk/"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: ">= :tahoe"

  app "AfterTalk.app"
  binary "#{appdir}/AfterTalk.app/Contents/MacOS/aft"

  zap trash: [
    "~/Library/Application Support/AfterTalk",
    "~/Library/Application Support/AfterTalkGUI",
    "~/Library/Caches/com.codebutler.aftertalk",
    "~/Library/Preferences/com.codebutler.aftertalk.plist",
  ]
end
```

### Self-Hosted Cloudflare R2 Package Repositories (APT, Pacman, Sparkle, `latest.json`)

The one-line Linux installer (`curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh`, with `--cli` for headless `aftertalk-cli` or `--dry-run` to preview) automatically configures the signed APT or Pacman repository below.

Stable tagged releases automatically publish to AfterTalk's self-hosted Cloudflare R2 bucket (`aftertalk`, public base URL `https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev`):

- **APT repository (`/apt/`):** GPG-signed `dists/stable/InRelease`, `Release.gpg`, `Packages.gz`, and `pool/main/a/aftertalk/*.deb` with the packages of every stable GitHub release. The public key is `apt/aftertalk-archive-keyring.gpg` (also at `/aftertalk-archive-keyring.gpg`).
  ```bash
  sudo install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/apt/aftertalk-archive-keyring.gpg \
    | sudo tee /etc/apt/keyrings/aftertalk-archive-keyring.gpg >/dev/null
  sudo tee /etc/apt/sources.list.d/aftertalk.sources >/dev/null <<'EOF'
  Types: deb
  URIs: https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/apt
  Suites: stable
  Components: main
  Signed-By: /etc/apt/keyrings/aftertalk-archive-keyring.gpg
  EOF
  sudo apt update
  sudo apt install aftertalk        # or aftertalk-cli for headless / Raspberry Pi Lite
  ```
- **Pacman repository (`/arch/x86_64/` and `/arch/aarch64/`):** Built in `archlinux:latest` via `scripts/build-arch-repo.sh` from `AfterTalk-<version>-linux-<arch>.tar.gz` and `packaging/arch/PKGBUILD-bin`, GPG-signed (`*.pkg.tar.zst.sig` and `repo-add --sign aftertalk.db.tar.gz`), and synced to R2 with zero third-party AUR dependency.
- **Docker image (`ghcr.io/codebutler/aftertalk`):** The `docker-image` job of `release.yml` puts the release's own CLI tarballs for `x86_64` and `aarch64` into `deploy/docker/Dockerfile` (`AFT_FROM=release`), starts the image for both with `scripts/test-docker-image.sh`, and then pushes it with the version as its tag. Only the newest stable release moves `latest`. A dry run builds and tests the image but pushes nothing. Pull requests that change the Dockerfile or the packaging build it both ways (`.github/workflows/docker.yml`).
- **Update feeds (`/latest.json` and `/appcast.xml`):** Uploaded to R2 root with `Cache-Control: public, max-age=300` so clients see new releases within 5 minutes.
- **AppImage `.zsync`:** `scripts/package-linux.sh` embeds `gh-releases-zsync|codebutler|AfterTalk|latest|AfterTalk-*-linux-<arch>.AppImage.zsync` into AppImages and runs `zsyncmake` when available; `.github/workflows/release.yml` installs a pinned `appimagetool` (`.github/scripts/install-appimagetool.sh`) and `zsync`, fails when the AppImage can't be built, and uploads `*.AppImage.zsync` alongside release assets so `appimageupdatetool` downloads only changed blocks.

#### GitHub Actions Repository Secrets for Release Publishing

All R2, Sparkle, GPG, and Sentry upload steps are gracefully gated so dry-run or partially configured releases never fail:

- **Pre-configured:** `R2_BUCKET` (`aftertalk`), `R2_ENDPOINT`, `R2_PUBLIC_URL`, `SENTRY_DSN`, `SENTRY_ORG`, `SENTRY_PROJECT`, `SPARKLE_PRIVATE_ED_KEY`, `SPARKLE_PUBLIC_ED_KEY`, `APT_GPG_PRIVATE_KEY`
- **Remaining / optional secrets:**
  - `R2_ACCESS_KEY_ID` & `R2_SECRET_ACCESS_KEY` — Cloudflare R2 S3 API token with read/write access to `aftertalk` (enables APT, Pacman, `latest.json`, and `appcast.xml` syncing)
  - `SENTRY_AUTH_TOKEN` — Sentry auth token for uploading macOS `.dSYM` bundles and Linux split DWARF debug symbols during tagged releases
  - `APT_GPG_PASSPHRASE` (optional) — passphrase if `APT_GPG_PRIVATE_KEY` is passphrase-protected

## Supported Features

### Authentication Methods
- Guest access (`No User Authent`)
- Cleartext Password (`Cleartxt Passwrd`)
- Randnum Exchange (`Randnum Exchange`)
- 2-Way Randnum Exchange (`2-Way Randnum exchange`)
- DHCAST128 (`DHCAST128`, client & server) and DHX2 (`DHX2`, client & server for AFP 3.x / Mac OS X)
- Password change (`FPChangePassword` `0x24`, client & server across Cleartext, Randnum, 2-round-trip DHCAST128, and 3-round-trip DHX2)

### Transport & Discovery Protocols
- **TCP/DSI** - AFP over TCP/IP (port 548) client & server, with Bonjour (`_afpovertcp._tcp`) and SLPv1/SLPv2 (UDP 427) discovery and advertisement
- **EtherTalk** - Native AppleTalk Phase 2 over Ethernet via BPF (macOS) / `AF_PACKET` (Linux) / rootless `udp://` L2 hubs
- **LToUDP** - Zero-privilege LocalTalk over UDP multicast (`239.192.76.84:1954`) for Mini vMac, Snow, and TashRouter
- **TashTalk USB LocalTalk** - Native 1 Mbps / 8N1 / RTS-CTS USB serial LocalTalk transport and Phase 1 router port (`AppleTalkCore/TashTalk`, no `tashtalkd` daemon needed) for Ethernet-less Classic Macs over PhoneNET
- **ARAP 1.0 / 2.0 Dial-In (`Sources/ARAPServer`)** - MNP4 async framing (V.42 Annex A), Hayes AT null-modem emulator & physical modem answerer (`RING` → `ATA`), DES mutual challenge-response & guest auth, and virtual `ARAPRouterPort` bridging dial-in Macs over USB serial or TCP (WiModem232) into `AppleTalkRouter`
- **AURP (RFC 1504)** - AppleTalk over IP exterior-router tunneling (UDP port 387) for Apple Internet Router, `jrouter`, and GlobalTalk (including passive/wildcard LAN AURP peering for BlueSCSI Wi-Fi Macs; the first peer that opens a connection keeps the tunnel until it goes silent)
- **Serverless P2P (Trystero/Nostr + WebRTC)** - Mutual-consent encrypted peer-to-peer AppleTalk tunneling over standard WebRTC DataChannels (`libdatachannel` native ↔ browser `RTCPeerConnection`, STUN/TURN), with automatic network-number collision remapping (`40000–64999`)
- **AppleTalk Routing & Zones** - Built-in Phase 2 RTMP/ZIP router (Seed, Soft-Seed, Non-Seed), ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`), and NBP `BrRq` / `FwdReq`
- **Apple Network Assistant (ANA 3.6–4.0) & ARD 1.0–1.2 (`NetCommander`)** - Authentic AppleTalk DDP (`socket 0x27`, `type 0xAF`, NBP `"MLS 2.0"`) & IPv4 UDP `3283` admin client (`Sources/AppleNetworkAssistant`, `aft ana`, and **Chooser → Remote Control** + live Remote Screen windows): 4-tier auth (Classic `Hash32`+`"Mike"`, ANA 3.x `Hash32`, ARD 1.2 `"DHEX"` 512-bit DH + MD5 + AES-128-ECB, ARD 1.0 `crypt`+SHA-1), unauthenticated discovery (`0x15`→`0x06`) & 226 B status (`0x14`→`0x01`), inventory, messages, Screen Curtain, open apps, Empty Trash, logout, power, Wake-on-LAN, 32×32 adaptive-palette RGB555 tiles + 4,001-slot cache + Classic CLUT/rects + 32-packet ARQ, and interactive Control (`0x20`)
- **Timbuktu Pro (Classic 68k / PowerPC)** - Authentic AppleTalk ATP+ADSP (NBP `"Timbuktu Host"`) & TCP/IP (`UDP 407` + dynamic TCP) remote screen, control, and FlashNote client (`Sources/TimbuktuProtocol`, `aft timbuktu`, and **Chooser → Remote Control** + Platinum Remote Screen windows): Guest, Legacy Scrambled & Double-Pass FIPS 46-3 DES challenge-response auth, QuickDraw Protocol (QDP) 1/2/4/8/16/32 bpp framebuffer decoder with `PUP_SmallCache`/`PUP_BigCache` & `PixPat` tiling, interactive mouse/ADB keyboard injection, and Service 2 FlashNotes with file attachments
- **MacIP (`IPGATEWAY`)** - IP-over-AppleTalk (DDP type 22) gateway with userspace TCP/UDP/ICMP NAT for MacTCP & Open Transport
- **Retro HTTP Proxy & TLS Bridge (`Sources/RetroProxy`)** - HTTP/1.0–1.1 proxy (`passthrough`, `retro` HTML/CSS + image transcoding, `wayback`) and plaintext-to-TLS 1.3 / STARTTLS port-forwarding bridge
- **Chat (`Sources/AfterTalkChat`)** - GlobalTalk Chat rooms and client (`ATP`, protocol versions 1 to 5)
- **Time Server (`Sources/TimeServer`)** - AppleTalk TimeLord (`ATP` socket `204`) and local RFC 4330 SNTP/NTP (`UDP 123`)
- **Classic Mac & Apple II NetBoot (`NetBootServer`)** - Read-only RFC 1350 + RFC 2347/2348/2349 TFTP (`blksize`/`tsize`/`timeout`), safe ProxyDHCP BSDP (`AAPLBSDPC`, `yiaddr = 0.0.0.0`), optional strictly-filtered NetBoot 1.0 BOOTP (`macnc`), `.nbi` discovery (`NBImageInfo.plist`), per-client writable shadow `.img` provisioning backed by `AFPServer` over TCP/DSI, and Apple IIgs / Apple IIe diskless `a2boot` over AppleTalk NBP/ATP + AFP 1.1/2.0 (`ProDOS Info` + `HasConfigInfo`, verified live on Apple IIgs ROM 03 in headless GSport over LToUDP)
- **PAP (Printer Access Protocol), LPR & AirPrint / IPP Everywhere (`PAPProtocol`, `AirPrintBridge`)** - Full PAP client, LaserWriter Utility, simultaneous multi-printer virtual server (`LaserWriter` PostScript DSC 2.0, `ImageWriter` 8-pin 72/144 dpi + 4-color CMYK ribbon + green-bar paper, `LQ` 24-pin 216 dpi, `DeskWriter` HP PCL3 modes 0–3 + CMY/KCMY/RGB, `Color StyleWriter` / `GrayShare` capture, pure-Swift PNG & multi-page PDF output, and RFC 1179 LPR), plus the AirPrint / IPP 2.0 / IPP Everywhere bridge (RFC 8010/8011, PWG 5100.14, Apple URF & PWG-Raster decoding, FIFO PAP queuing)
- **Program Linking (PPC Toolbox & `eppc://`)** - Remote Apple Events over ADSP (`PPCToolBox`, `IPCListPorts`, `PPCStart`/`PPCWrite`/`PPCRead`/`PPCEnd`) and Mac OS 9 `eppc://` TCP port 3031, `AEDesc`/`'aevt'` binary codec, and `GetAETE` (`'aete'`) scripting dictionary decoder
- **Packet Dissector** - Live inspection of AARP, DDP, RTMP, ZIP, NBP, ATP, ASP, AFP, PAP, AEP, and ADSP packets in CLI and GUI

### File Operations
- Browse directories across multi-volume, multi-server sessions
- Read/write data and resource forks with progress display
- Create/delete files and folders, rename, move, and copy
- Resource fork and FinderInfo preservation (AppleDouble / extended attributes)
- Classic Mac archive & disk image workflows: auto-decode `.bin`/`.hqx` and lossless `__MACOSX` `.zip` on upload, unpack `.zip` / extract `.sit` archives, export any AFP file or folder as lossless Mac `.zip` (or single files as MacBinary III `.bin`), and browse `.dsk`/`.img`/`.smi` HFS disk images directly in Platinum Finder
- Desktop database (DTDB) icon & application mapping support

### Protocol Support
- AFP 1.1 (System 6.0.x AppleShare, AppleShare Workstation Boot, Apple IIgs GS/OS), AFP 2.0 (including 6-byte `ProDOS Info` for Apple IIgs GS/OS and Apple A/UX 3.1.1), 2.1 (System 7.x & Apple A/UX 3.1.1 — verified live end-to-end bidirectionally on A/UX 3.1.1 in headless Snow Docker over EtherTalk Phase 2 for both A/UX client → AfterTalk server and AfterTalk `aft` client → **AppleShare Pro 1.1** server: NBP/AEP, all 4 UAMs including `No User Authent`, `Cleartxt passwrd`, `Randnum exchange`, and `2-Way Randnum exchange`, `FPGetSrvrMsg`, `FPChangePassword`, Desktop DB, dual forks, FinderInfo, MacRoman, `:`↔`/`, and PAP LaserWriter printing, alongside wire-loopback test suites), 2.2, and AFP 3.0 / 3.1 / 3.2 (`AFPX03` / `AFP3.1` / `AFP3.2` over TCP/DSI for Mac OS X 10.0–10.6: `FPLoginExt`, DHX2 UAM, UTF-8 long filenames with NFC/NFD normalization, 64-bit `>2 GB` `FPReadExt`/`FPWriteExt`/`FPByteRangeLockExt`/`FPSetForkParms`, `FPEnumerateExt`/`FPEnumerateExt2`, `FPGetSessionToken`/`FPDisconnectOldSession`, and 64-bit volume capacities) — client & server
- AFP server messages (`FPGetSrvrMsg`, MacRoman & AFP 3.0+ UTF-8) and asynchronous ASP/DSI Attention notifications (login greetings, live server broadcasts, ASIP 6.2.0 shutdown countdown cadence, cancellations, targeted user disconnect, `0x3001` server notifications, and disconnect/crash notices)
- MacRoman & UTF-8 (`kFPUTF8Name`) filename encoding and AppleDouble format

### Not Yet Supported
- Kerberos (`Client Krb v2`) authentication

## FSKit Extension (macOS 26+)

The FSKit extension provides native Finder integration (credentials are read from macOS Keychain). See [`AGENTS.md`](../AGENTS.md) for detailed setup instructions.

```bash
# Mount an AFP volume in Finder
mount -F -t aft "aft://<username>@192.168.1.100:548/" /tmp/afpmount
```

## Project Structure

```
AfterTalk/
├── Sources/
│   ├── AFPFuse/               # Pure-Swift Linux FUSE 3 filesystem & /dev/fuse mount driver
│   ├── AFPProtocol/           # AFP 1.1/2.x/3.x client, DSI, & AppleTalk ASP transport
│   ├── AFPServer/             # AFP 1.1/2.x/3.x file server (ASP/EtherTalk, LToUDP, TashTalk, TCP/DSI, SLP, DHX2, UTF-8, 64-bit Ext, ProDOS Info, DiskImageVolume, RemoteAFPProxyVolume & P2P ACLs)
│   ├── AFPSession/            # High-level AFP session management
│   ├── ARAPServer/            # ARAP 1.0/2.0 & PPP dial-in server (MNP4/HDLC framing, DES/PAP/CHAP auth, AT modem, RouterPort)
│   ├── AfterTalkCLI/          # CLI tool (aft: talk, afp, print, ppc, macip, time, netboot, router, p2p, proxy, ana, timbuktu, mac, mcp, update)
│   ├── AftProgram/            # Entry point of `aft`; runs AfterTalkCLI
│   ├── AfterTalkClient/       # Shared client services (browser tree, transfers, AFP probing, saved passwords)
│   ├── AfterTalkEmbed/        # WebAssembly (WASI) station reactor module (AfterTalkEmbed.wasm)
│   ├── AfterTalkEmbedKit/     # Pure-Swift embeddable station ABI, records & host-backed volume
│   ├── AfterTalkFS/           # macOS 26+ FSKit extension
│   ├── AfterTalkGUI/          # Classic Mac OS 9 Platinum Finder/Chooser GUI (also hosts AfterTalk.app on macOS)
│   ├── AfterTalkHelper/       # Privileged macOS XPC helper daemon
│   ├── AfterTalkMCP/          # Official Swift MCP SDK server, Unix socket GUI bridge, Streamable HTTP & approval store
│   ├── AppleNetworkAssistant/ # Authentic ANA 3.6–4.0 / ARD 1.0–1.2 NetCommander (DDP 0x27 & UDP 3283) client & tile/ARQ engine
│   ├── AppleTalkCore/         # EtherTalk/AARP/DDP/RTMP/ZIP/NBP/ATP/ADSP/LToUDP/TashTalk/AURP & packet dissector
│   ├── AppleTalkP2P/          # Serverless P2P Trusted Peers (Trystero/Nostr, WebRTC DataChannel, remapper)
│   ├── AppleTalkRouter/       # Built-in Phase 1/2 AppleTalk Internet Router (EtherTalk, udp-eth QEMU, LToUDP, TashTalk, ARAP, AURP, P2P)
│   ├── ClassicMacArchives/    # MacBinary I/II/III, BinHex 4.0, StuffIt Classic/5, Mac .zip (__MACOSX), recursive unpacker, & HFS/DC42/NDIF/APM disk images
│   ├── ClassicMacFormats/     # Type & Creator, AppleDouble, resource fork, icon, snd, PICT, MacPaint, styl & HyperCard decoders
│   ├── HybridCrypto/          # Post-quantum hybrid keys, signed & sealed messages, encrypted records (P2P, remote admin, TLS)
│   ├── MacIPGateway/          # MacIP IP-over-AppleTalk gateway (DDP type 22 + userspace NAT)
│   ├── NetBootServer/         # Classic Mac & Apple II NetBoot (TFTP + BSDP ProxyDHCP + NetBoot 1.0 BOOTP + AFP shadows + Apple IIgs/IIe a2boot)
│   ├── PAPProtocol/           # AppleTalk PAP (LaserWriter, ImageWriter II/LQ, DeskWriter PCL3, StyleWriter) & LPR
│   ├── AirPrintBridge/        # AirPrint / IPP 2.0-to-AppleTalk bridge (RFC 8010/8011, PWG 5100.14, Apple URF, PWG-Raster)
│   ├── PPCToolbox/            # Program Linking / PPC Toolbox client (ADSP & eppc://), AEDesc & 'aete' codecs
│   ├── AppleScriptEngine/     # Pure-Swift, WASI-safe AppleScript lexer, parser, syntax highlighter & evaluator
│   ├── RetroProxy/            # Retro HTTP proxy (passthrough/retro/wayback) & TLS 1.3 / STARTTLS bridge
│   ├── Shared/                # Common networking types
│   ├── TimbuktuProtocol/      # Farallon/Netopia Timbuktu Pro (AppleTalk ATP+ADSP & TCP/IP UDP 407), DES auth, QDP & FlashNotes
│   ├── AfterTalkChat/         # Chat rooms in the protocol of GlobalTalk Chat, server and client
│   ├── TimeServer/            # AppleTalk TimeLord (ATP) & RFC 4330 SNTP/NTP server/client
│   └── Utilities/             # Mac text encodings, hashes, PNG, and small helpers every module uses
├── Packages/
│   └── SwiftImGui/            # Declarative Dear ImGui + Mac OS 9 Platinum CDEF/WDEF & native multi-window
├── Tests/                     # Unit, loopback, & live P2P protocol tests
├── packaging/arch/            # Arch Linux / Omarchy PKGBUILD, PKGBUILD-bin, .desktop, setcap install, hicolor icons
├── scripts/                   # Release packaging, WASM build/test/web harness, Wayland, VM lab, daemon & screenshot scripts
└── docs/                      # Protocol specs, reverse-engineering notes, screenshots, Test Matrix, VM lab setup & this reference
```

## Testing

```bash
swift test
```

### Test Matrix & Classic Mac QEMU Lab

AfterTalk maintains a declarative 17-subsystem test catalog ([`docs/test-matrix/catalog.json`](test-matrix/catalog.json)), a static zero-dependency status dashboard ([`docs/test-matrix/index.html`](test-matrix/index.html)), and a pure-Python multi-VM lab harness ([`scripts/vm-lab/aft-vm-lab`](../scripts/vm-lab/aft-vm-lab)) targeting 11 platforms: modern hosts (macOS, Linux), System 6.0.8 (`Snow`/`Mini vMac` over LToUDP), System 7.5.5, System 7.6.1 & Mac OS 8.1 (`q800` m68k), Mac OS 9.2.2 & Mac OS X 10.4 Tiger (`mac99` PPC), **Apple A/UX 3.1.1 + AppleShare Pro 1.1** (verified live end-to-end in headless Snow Docker via `scripts/vm-lab/snow-docker/`), **Apple IIgs ROM 03** (diskless `a2boot` + AFP 2.0 ProDOS verified live end-to-end in headless GSport over LToUDP), and WebAssembly (WASI). See [`docs/testing/VM_LAB_SETUP.md`](testing/VM_LAB_SETUP.md) or run `./scripts/vm-lab/aft-vm-lab setup-guide` for golden-image preparation and usage.

```bash
# View the interactive Test Matrix dashboard locally
python3 -m http.server -d docs/test-matrix 8080

# Validate the VM lab harness and catalog schema
python3 -m unittest discover -s scripts/vm-lab

# Drive real System 7.5.5 and Mac OS 8.1 guests against aft (Linux, root)
sudo python3 scripts/vm-lab/live_tests.py --aft .build/debug/aft
```

## WebAssembly Browser App (WebGL2)

The full AfterTalk desktop interface (Swift + C++ Dear ImGui + Mac OS 9 Platinum WDEF/CDEF/QuickDraw) compiles to `wasm32-unknown-wasip1` using the Swift 6.4.4 WASI SDK and runs live in modern browsers over WebGL2 at 2× Retina HiDPI.

### Features in the Browser

- **Zero-copy WebGL2 renderer** (`scripts/wasm/gui/webgl-imgui.js`) drawing Dear ImGui `ImDrawData` vertex/index buffers, scissor clip rects, Charcoal/Geneva fonts, and 54 bundled 32×32/16×16 Classic Mac icons directly from WebAssembly linear memory.
- **Real EtherTalk Phase 2 virtual NIC** backed by `QueuedFrameDevice` + `AppleTalkNode` (`aftertalk_eth_tx` / `aftertalk_eth_rx`), running AfterTalk's real `AFPServerCore`, `AFPClient`, `PAPMultiPrinterServer` (`AfterTalk LaserWriter`), and live `NBPBrowseService` directly inside WebAssembly.
- **Interactive Browser Virtual AppleTalk LAN Demo** (`scripts/wasm/demo/`): A Mac OS 9 Platinum browser desktop running AfterTalk side-by-side with four live Classic Mac OS emulators — **System 6.0.8** (Snow Macintosh SE/30 with DaynaPORT SCSI/Link EtherTalk Phase 2 & AppleShare Workstation), **System 7.5.5** (Basilisk II Quadra 650 with Personal File Sharing, auto-started on load), **Mac OS 8.1** (Basilisk II Quadra 650 with Apple Network Assistant 3.6.1 & Personal File Sharing), and **Mac OS 9.0.4** (SheepShaver PowerPC G3 with EtherTalk Phase 2 & File Sharing), each with **AfterTalk Chat** on its desktop and a chat room of AfterTalk to join, and each in a window resizable from its bottom-right grow box (the screen scales with its aspect ratio locked and snaps to whole multiples), with standard zoom (actual size) and collapse boxes — over a pure-JS IEEE 802.1D L2 learning Ethernet switch (`l2-switch.mjs`), complete with an auto-started **`AfterTalk LaserWriter`** virtual AppleTalk PAP print server that lazy-loads Ghostscript WASM in a Web Worker (`gs-worker.mjs`) to convert real LaserWriter 8 PostScript jobs into `.pdf` downloads, default-on browser P2P peering (`p2p-bridge.mjs`) that automatically initializes fresh profiles with a deterministic `AfterTalk-<4HEX>` display name and unique per-browser AppleTalk zone, peers open `/demo/` tabs over `BroadcastChannel` (with WebRTC peering to remote browsers or native AfterTalk and `?nop2p=1` opt-out), and bridges booted virtual Macs on `wasm0` across P2P via AfterTalk's real `AppleTalkRouter` and `NetworkNumberRemapper` (with automatic cable-range collision remapping and non-bridged peer isolation), a WebAudio + `getUserMedia()` `AudioWorklet` bridge (`webaudio-ana.mjs`) for live ANA Microphone Announce and Two-Way Voice Talk, a COOP/COEP `SharedArrayBuffer` service worker (`sw.js` / `boot.js`) for static hosts, and a configurable asset manifest (`machines.json` / `DEMO_ASSET_BASE_URL`) so ROMs, disk images, and Ghostscript WASM binaries stay outside git. The hosted disks stay unchanged: `scripts/wasm/preinstall_chat.py` adds AfterTalk Chat when the website is built and saves only what differs, which the page applies while a Mac loads. The emulators and Ghostscript only start when their SHA-256 is the one in `verified-program.mjs`, so change it there after uploading another build. For tests, `?assets=<address>` picks another place for them on the same site, on a configured asset host or, while the page itself runs on this computer, on another local server; other addresses are ignored.
- **Classic Mac media & viewers**: Finder-style **Spacebar Quick Look** (with live arrow-key selection-following across File Browser and Disk Image Browser for PICT, raster images, SimpleText `'TEXT'` + `'styl'`, plain text, `'snd '` audio with waveform & Web Audio playback, archive/disk-image summary cards, and Classic Mac fallback info cards), ResEdit-style Resource Fork Viewer, Light & Dark Platinum appearance switching, and Classic Mac OS 9 top menu bar.
- **Drag-and-drop & file download**: Drop `.dsk`, `.img`, `.sit`, `.hqx`, `.bin`, or any file onto the canvas to upload it straight into the active browser volume or inspect archives/resources, and export files directly through the browser download bridge.

### Build & Run Locally

```bash
# Build Release standalone WebAssembly app inside Docker (swift:6.4.4-noble + Swift 6.4.4 WASI SDK)
# and start a local HTTP preview server on http://127.0.0.1:8080/
./scripts/build-wasm-gui.sh --docker --serve 8080

# Or build natively if Swift 6.4.4 + swift-6.4.4-RELEASE_wasm SDK are installed locally
./scripts/build-wasm-gui.sh --serve 8080

# Build & serve the interactive Virtual AppleTalk LAN browser desktop demo (with COOP/COEP headers)
# Staging Basilisk II + ROM + System 7.5.5 disk locally into gitignored .build-wasm-demo/
./scripts/build-wasm-demo.sh --docker --yore-dir ~/code/pc --serve 8080

# Or point the staged demo at a Cloudflare R2 / remote asset base URL
DEMO_ASSET_BASE_URL=https://assets.example.com/machines/ ./scripts/build-wasm-demo.sh --docker --serve 8080

# Run pure-JS unit tests & headless Chromium E2E verification
node --test scripts/wasm/demo/*.test.mjs scripts/wasm/demo/vnet/*.test.mjs
node scripts/wasm/gui/verify-browser.mjs .build-wasm-gui/dist /tmp/aftertalk-wasm-shots
node scripts/wasm/demo/verify-demo.mjs .build-wasm-demo/dist /tmp/aftertalk-wasm-demo-shots
node scripts/wasm/demo/verify-vnet-p2p.mjs .build-wasm-demo/dist /tmp/aftertalk-vnet-shots

# Put AfterTalk Chat on the demo's Macs (needs hfsutils, and classic/build from classic/README.md), then use it on each
python3 scripts/wasm/preinstall_chat.py classic/build/AfterTalkChat.bin .build-wasm-demo/dist/disk-changes
node scripts/wasm/demo/verify-chat-app.mjs .build-wasm-demo/dist /tmp/aftertalk-demo-chat
```

## Telemetry & Privacy

### Anonymous Launch & Daily Heartbeat Telemetry

Release builds of the AfterTalk desktop app and long-running headless `aft` server/daemon commands (`afp serve`, `router start`, `print serve`, `proxy`, `talk arap`/`dialin`, `macip start`, `p2p run`, `time serve`, `netboot serve`, standalone `mcp`, and Linux FUSE `afp mount`) send one anonymous launch ping (`TelemetryDeck.Session.started`) and one periodic heartbeat (`app.heartbeat`) every 24 hours while running to [TelemetryDeck](https://telemetrydeck.com/) (`https://nom.telemetrydeck.com/v3/com.codebutler/`) using a locally SHA-256-hashed random install UUID. Only coarse app version, OS/version, CPU architecture, and runtime surface (`gui` vs. `cli-server`) are sent — no IP addresses, hardware serials, usernames, hostnames, AppleTalk zones, CLI arguments, or file data are ever collected or stored. Short-lived one-shot `aft` commands never send telemetry.

Policy is re-evaluated fresh on launch and before every 24-hour heartbeat tick. Telemetry is automatically disabled in `DEBUG` builds, CI environments, and automated capture/demo/idle-purity runs (`CI`, `AFTERTALK_CAPTURE_DIR`, `AFTERTALK_SCREENSHOT_MODE`, `AFTERTALK_WAYLAND_DEMO`, `AFTERTALK_IDLE_PURITY_CHECK`), and can be opted out anytime in **Settings → Application → General** (**Send anonymous telemetry**), which also covers the `aft` commands that the same user runs on that computer (it leaves the file `~/.config/aftertalk/no-telemetry`), or via `DO_NOT_TRACK=1` / `AFTERTALK_NO_TELEMETRY=1`.

### Anonymous Crash Reporting (macOS & Linux)

Release builds ship with AfterTalk's public Sentry ingest DSN (`codebutler/aftertalk`, overridable via `AfterTalkSentryDSN` in `Info.plist` or `AFTERTALK_SENTRY_DSN`) to capture fatal crashes and stack traces across macOS (`AfterTalk.app`, `AfterTalkFS.appex`, `AfterTalkHelper`, and `aft`) and Linux (`AfterTalk` desktop app and `aft` CLI):

- **macOS:** Uses `sentry-cocoa` (`Sentry-WithoutUIKitOrAppKit`, Mac App Store & App Sandbox compatible, with view hierarchy, screenshot, session replay, swizzling, breadcrumb, and network tracing disabled).
- **Linux:** Installs an async-signal-safe POSIX fatal signal handler (`SIGSEGV`, `SIGABRT`, `SIGILL`, `SIGTRAP`, `SIGBUS`, `SIGFPE`) that writes a crash record under `$XDG_CACHE_HOME/aftertalk/crashes/` (or `~/.cache/aftertalk/crashes/`), preserves default exit/core behavior, and uploads it as a standard Sentry Envelope on the next launch off the main thread.
- **What is collected:** OS version, app version/build, CPU architecture, crash signal/exception type, and anonymized stack trace frames (library, symbol, offset, filename without user path).
- **What is stripped / never collected (`sendDefaultPii = false`):** All reports pass through the shared `CrashReportSanitizer` before leaving the machine, removing user home directory prefixes (`/Users/<name>/` and `/home/<name>/` → `~/`), IPv4/IPv6 addresses, AppleTalk `net.node.socket` addresses and NBP `Object:Type@Zone` names, AFP/AFT/EPPC/PAP URLs and credentials, Tailscale (`*.ts.net`) and mDNS (`*.local`) hostnames, peer IDs, device hostnames, environment variables, local stack variables, breadcrumbs, and command-line arguments.
- **No-op by default & opt-out controls:** Crash reporting is a complete no-op (zero network calls) when no DSN is configured (`AfterTalkSentryDSN` Info.plist key or `AFTERTALK_SENTRY_DSN` environment variable), in `DEBUG` builds, in CI or screenshot capture runs (`CI`, `AFTERTALK_CAPTURE_DIR`, `AFTERTALK_SCREENSHOT_MODE`), when unchecked in **Settings → Application → General** (**Send anonymous crash reports**; this also covers `aft` for the same user, through the file `~/.config/aftertalk/no-crash-reports`), or when `DO_NOT_TRACK=1`, `AFTERTALK_NO_TELEMETRY=1`, or `AFTERTALK_NO_CRASH_REPORTS=1` is set.
- **Release symbolication:** Tagged releases optionally upload macOS `.dSYM` bundles and Linux split DWARF `.debug` files when `SENTRY_AUTH_TOKEN`, `SENTRY_ORG`, and `SENTRY_PROJECT` (and optional `SENTRY_URL`) secrets are configured in GitHub Actions.

## Contributing

Contributions are welcome. Please read [`AGENTS.md`](../AGENTS.md) and consult the protocol documentation in `docs/` before implementing new features.

## Acknowledgments

- Apple's [Inside AppleTalk](https://developer.apple.com/library/archive/documentation/mac/pdf/Networking/AppleTalk_Filing_Protocol.pdf) documentation
- The [Netatalk](https://netatalk.io/) project
- The Mac emulation & GlobalTalk communities

## License

[MIT License](../LICENSE)
