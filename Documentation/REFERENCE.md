# AfterTalk — Technical, CLI & Protocol Reference

> Dense, grep-friendly technical reference for power users and AI agents.
> For human-friendly guides (with both AfterTalk and Classic Mac OS screenshots), see the [AfterTalk Documentation Website](https://codebutler.github.io/AfterTalk/) or fetch [`llms.txt`](https://codebutler.github.io/AfterTalk/llms.txt) / [`llms-full.txt`](https://codebutler.github.io/AfterTalk/llms-full.txt).

---

## 1. Platform & Build Requirements

- **Swift 6.2+** required (`swift-binary-parsing` requires Swift 6.2).
- **macOS 14+** for `aft` CLI and `AfterTalkGUI` (Metal).
- **macOS 26 (Tahoe)+** for `AfterTalk.app` / `AfterTalkFS.appex` (FSKit extension) / `AfterTalkHelper` (privileged XPC launchd daemon).
- **Linux (`x86_64` & `aarch64`)**:
  - Prebuilt release packages statically link Swift (`--static-swift-stdlib`) against a **Debian 12 Bookworm (`glibc 2.36`) compatibility floor** — runs with zero Swift installation on Raspberry Pi OS Bookworm (Debian 12) & Trixie (Debian 13), Debian 12+, Ubuntu 22.04/24.04+, and Arch Linux / Omarchy.
  - `AfterTalkGUI` requires `sdl3` (`sdl3.pc`), OpenGL 3.3 Core (with automatic **OpenGL ES 3.0 `#version 300 es`** fallback on Raspberry Pi 4/5 Broadcom V3D GPUs), `libpng`, and `fuse3`. Native Wayland (`SDL_VIDEODRIVER=wayland`) spawns independent `xdg_shell` toplevels, overflowing `xdg_popup` menus, and auto-floating hints for Sway/Hyprland/Omarchy.
  - Native `AF_PACKET` EtherTalk requires root or `sudo setcap cap_net_raw,cap_net_admin=eip /usr/bin/aft /usr/bin/AfterTalkGUI` (applied automatically by `.deb` and Arch `postinst`). `TCP/DSI`, `LToUDP`, `AURP`, `P2P`, `Retro Proxy`, and `udp://` rootless QEMU L2 hubs require zero elevated privileges.
- **Xcode project**: `project.yml` is the source of truth (`AfterTalk.xcodeproj/` is gitignored). Run `xcodegen generate` before opening Xcode or running `xcodebuild`.

---

## 2. Release Artifacts & Packaging Scripts

Published on tagged releases (`v*`) via [`.github/workflows/release.yml`](../.github/workflows/release.yml):

| Platform | Artifact | Notes |
| --- | --- | --- |
| **macOS** | `AfterTalk-<version>-macOS.dmg` | Developer ID signed, hardened runtime, notarized & stapled. Includes `AfterTalk.app`, `AfterTalkFS.appex`, `AfterTalkHelper`, and bundled `aft` CLI (`AfterTalk.app/Contents/MacOS/aft`). |
| **Raspberry Pi / Headless Linux** (`arm64`, `amd64`) | `aftertalk-cli_<version>_<arch>.deb` / `AfterTalk-CLI-<version>-linux-<arch>.tar.gz` | Headless `aft` CLI only, zero GUI dependencies, `--static-swift-stdlib`, glibc 2.36+ floor, automatic `setcap` in `postinst`. |
| **Desktop Debian / Ubuntu / RPi OS** (`amd64`, `arm64`) | `aftertalk_<version>_<arch>.deb` | Installs `aft`, `AfterTalkGUI` (GL 3.3 + GLES 3.0 fallback), resources, `.desktop`, icons, `fuse3`/SDL3 deps, and `setcap`. |
| **Linux Tarball / Arch** (`x86_64`, `aarch64`) | `AfterTalk-<version>-linux-<arch>.tar.gz` | Consumed directly by `packaging/arch/PKGBUILD-bin` (`aftertalk-bin`). Source AUR package is `packaging/arch/PKGBUILD` (`aftertalk`). |
| **WebAssembly** | `AfterTalkEmbed-<version>.wasm` | `wasm-opt -Oz` WASI station reactor module verified against Node multi-station proofs. |
| **Checksums** | `SHA256SUMS.txt` | Verify with `sha256sum -c SHA256SUMS.txt --ignore-missing` or `shasum -a 256 -c`. |

- Local scripts: `scripts/package-macos.sh` (`--unsigned`, `--dry-run`, `--arch arm64|x86_64|universal`), `scripts/package-linux.sh` (`--cli-only`, `--dynamic-swift-stdlib`, optional `.AppImage`), `scripts/package-wasm.sh`, and `./scripts/validate-release-packaging.sh`.
- Release signing secrets in GitHub Actions: `MACOS_CERT_P12`, `MACOS_CERT_PASSWORD`, `APPLE_NOTARY_KEY_P8`, `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`, `APPLE_TEAM_ID` (default `ZJ9GEQ36AH`).

---

## 3. Complete CLI Reference (`aft`)

```text
aft [--log-level <level>] <command> [subcommand] [options]
```

Subcommands: `talk`, `afp`, `print`, `ppc`, `macip`, `time`, `netboot`, `router`, `p2p`, `proxy`, `ana`, `mcp`.

### `aft talk` (AppleTalk Discovery, Zones, Ping, Sniffer, ARAP)
```bash
# Zones
aft talk zones --interface vmenet0
aft talk zones --ltoudp                                   # 239.192.76.84:1954 (zero privileges)
aft talk zones --serial-device /dev/cu.usbserial-FT1234   # Native TashTalk USB LocalTalk (1 Mbps, RTS/CTS)
aft talk zones --aurp router.example.com                  # AURP RFC 1504 (UDP 387)

# Discover NBP entities & SLP servers
aft talk discover --interface vmenet0
aft talk discover --interface udp://127.0.0.1:15000       # Rootless QEMU L2 Ethernet hub
aft talk discover --interface vmenet0 --zone "Engineering"
aft talk discover --interface vmenet0 --type =            # All NBP types
aft talk discover --interface vmenet0 --all               # All NBP types across all zones
aft talk discover --interface vmenet0 --type LaserWriter --all
aft talk discover --interface vmenet0 --watch --timeout 5
aft talk discover --ltoudp --all
aft talk discover --serial-device /dev/cu.usbserial-FT1234
aft talk discover --aurp router.example.com --zone "GlobalTalk" --all
aft talk discover --slp                                   # AFP-over-TCP via SLP (UDP 427)

# Resolve, AEP Ping & Live Packet Dissector
aft talk resolve --interface vmenet0 65280.226.254
aft talk resolve --interface vmenet0 Mac9
aft talk ping --interface vmenet0 Mac9 --count 4 --size 32
aft talk sniff --interface vmenet0
aft talk sniff --interface vmenet0 --filter nbp,asp,zip --hex
aft talk sniff --ltoudp --count 50
aft talk sniff --aurp router.example.com

# ARAP 1.0 / 2.0 Dial-In Server (MNP4 V.42 Annex A + DES / Guest)
aft talk arap --tcp-port 2323 --guest --network 500 --zone "Dial-In"
AFTERTALK_ARAP_PASSWORD="<password>" aft talk arap \
  --serial /dev/cu.usbserial-FT232R --baud 57600 \
  --user powerbook --network 500 --zone "Dial-In" \
  --bridge-port vmenet0:100-105:Engineering
aft talk arap --serial /dev/ttyUSB0 --baud 57600 --modem-answer --guest
```

### `aft afp` (Client, Server, Password Change, Linux FUSE 3 Mount)
```bash
# Client connect (TCP/DSI, EtherTalk, LToUDP, TashTalk, AURP)
aft afp connect --host 192.168.1.100 --user <user> --password-stdin
aft afp connect --transport ethertalk --interface vmenet0 --host 65280.226.254 --user <user> --password-stdin
aft afp connect --ltoudp --host 0.142.250 --user <user> --password-stdin
aft afp connect --transport tashtalk --serial-device /dev/cu.usbserial-FT1234 --host 0.142.250 --user <user> --password-stdin
aft afp connect --aurp router.example.com --host 200.42.250 --user <user> --password-stdin
AFTERTALK_PASSWORD="<pw>" aft afp connect --host 192.168.1.100 --user <user> --command "ls"
AFTERTALK_PASSWORD="<pw>" aft afp connect --host 192.168.1.100 --user <user> --command "get RemoteFile.txt /tmp/local.txt"

# Change password (FPChangePassword 0x24: Cleartext, Randnum, DHCAST128)
AFTERTALK_PASSWORD="<old>" AFTERTALK_NEW_PASSWORD="<new>" aft afp passwd --host 192.168.1.100 --user <user>

# Server
aft afp serve --transport ethertalk --interface vmenet0 --name "AfterTalk" --volume /path/to/share:Share
aft afp serve --transport ethertalk --interface vmenet0 --tcp --name "AfterTalk" --volume /path/to/share:Share
aft afp serve --tcp-only --tcp-port 548 --name "AfterTalk" --volume /path/to/share:Share
aft afp serve --ltoudp --name "AfterTalk" --volume /path/to/share:Share
aft afp serve --transport tashtalk --serial-device /dev/cu.usbserial-FT1234 --name "AfterTalk" --volume /path/to/share:Share

# Linux FUSE 3 mount (exposes user.com.apple.ResourceFork & user.com.apple.FinderInfo xattrs)
aft afp mount /tmp/mac-share --host 192.168.1.100 --user <user> --password-stdin --volume "Macintosh HD"
fusermount3 -u /tmp/mac-share
```

**Interactive REPL commands:** `ls [-la] [path]`, `cd [path]`, `cat <file>`, `get <remote> [local]`, `put <local> [remote]`, `mkdir <path>`, `rm <path>`, `mv <src> <dst>`, `stat <path>`, `size <path>`, `df`, `settype <file> <type> <creator>`, `detecttype <file>`, `ldetecttype <local>`, `resdump <file> [type]`, `dtdb`, `passwd`.

### `aft print` (PAP & RFC 1179 LPR)
```bash
aft print discover --interface vmenet0
aft print list --ltoudp --type imagewriter,deskwriter
aft print status --interface vmenet0 "LaserWriter IIg"
aft print send document.pdf --interface vmenet0 --printer "LaserWriter IIg"
aft print send chart.png --ltoudp --printer "Studio ImageWriter" --color
aft print send notes.txt --ltoudp --printer "HP DeskWriter" --type deskwriter
aft print serve --interface vmenet0 --name "AfterTalk" \
  --type laserwriter,imagewriter,lq,deskwriter,stylewriter --green-bar \
  --output-dir ~/Desktop/Prints
aft print serve --ltoudp --type imagewriter --output-format png --green-bar
aft print serve --ltoudp --name "Virtual LaserWriter" --cups-printer My_Printer
```

### `aft ana` (Apple Network Assistant 3.6–4.0 / ARD 1.0–1.2 `NetCommander`)
```bash
aft ana list --interface vmenet0 [--all-zones]
aft ana list --ltoudp
aft ana list --transport udp --target 255.255.255.255
aft ana status --interface vmenet0 "Lab PowerMac G3"
aft ana status --transport udp 192.168.10.21
AFTERTALK_PASSWORD="xyzzy" aft ana info --interface vmenet0 "Lab PowerMac G3"
aft ana info --transport udp --user admin --password-stdin 192.168.10.21
aft ana message --interface vmenet0 --password-stdin "Lab PowerMac G3" "Save your work."
aft ana lock --interface vmenet0 --password-stdin --message "Eyes up front." "Lab PowerMac G3"
aft ana unlock --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana observe --interface vmenet0 --password-stdin --out screen.png "Lab PowerMac G3"
aft ana observe --transport udp --password-stdin 192.168.10.21 --out /tmp/mac-screen.png
aft ana input --transport udp --password-stdin 192.168.10.21 --action click --x 120 --y 80
aft ana input --transport udp --password-stdin 192.168.10.21 --action key --key o --modifiers command
aft ana input --transport udp --password-stdin 192.168.10.21 --action type --text "Hello Classic Mac"
aft ana launch|empty-trash|logout|ping|restart|shutdown|sleep|wake --interface vmenet0 --password-stdin "Lab PowerMac G3"
aft ana wol 00:0A:95:10:21:01
```

### `aft ppc` (Program Linking / PPC Toolbox & `eppc://`)
```bash
aft ppc hosts --interface vmenet0
aft ppc list --interface vmenet0 "Power Mac G4"
aft ppc list eppc://192.168.1.50:3031
aft ppc dictionary --interface vmenet0 "Power Mac G4" Finder --user eric --password-stdin
aft ppc action --interface vmenet0 "Power Mac G4" empty-trash --user eric --password-stdin
aft ppc action --interface vmenet0 "Power Mac G4" quit --app SimpleText
aft ppc send --interface vmenet0 "Power Mac G4" SimpleText aevt oapp
```

### `aft router`, `aft p2p`, `aft macip`, `aft proxy`, `aft netboot`, `aft time`, `aft mcp`
```bash
# Router (Seed / Soft-Seed / Non-Seed + EtherTalk / LToUDP / TashTalk / AURP / P2P / Rootless L2)
aft router start --port vmenet0:100-105:Engineering,QA --port ltoudp:200-200:LocalTalk
aft router start --port en0:softseed:100-105:Engineering --aurp-peer air.globaltalk.example:387
aft router start --port en0:100-105:Engineering --port tashtalk@/dev/cu.usbserial-FT1234:300:PhoneNET
aft router start --port udp://127.0.0.1:15000:100-105:ZoneA --port udp://127.0.0.1:15001:200-205:ZoneB

# Serverless P2P Trusted Peers (Trystero/Nostr + Ed25519/X25519 + remapping 40000-64999)
aft p2p id
aft p2p invite --apple-share --printing --bridge
aft p2p trust aft1... --note "Hey from 68kMLA!"
aft p2p status && aft p2p directory
aft p2p approve|revoke|block A7F2-91C4
aft p2p run --visibility discoverable --name "Eric's Mac" --zone "Eric's Lab"
aft p2p export --out ~/aftertalk-id.aftkey --passphrase "<passphrase>"
aft p2p import ~/aftertalk-id.aftkey --passphrase "<passphrase>"

# MacIP Gateway (DDP type 22 + userspace TCP/UDP/ICMP NAT)
aft macip start --interface vmenet0 --subnet 192.168.199.0/24 --dns 1.1.1.1
aft macip start --interface ltoudp --name "AfterTalk MacIP"

# Retro HTTP Proxy & TLS 1.3 Bridge
aft proxy serve --port 8080
aft proxy http --host 0.0.0.0 --port 8080
aft proxy tls --list-presets

# Classic Mac NetBoot 2.0 (ProxyDHCP BSDP yiaddr=0.0.0.0 + TFTP + AFP shadows) & optional NetBoot 1.0 BOOTP
aft netboot list --images-dir ~/NetBoot
sudo aft netboot serve --images-dir ~/NetBoot
sudo aft netboot serve --images-dir ~/NetBoot --enable-netboot1 \
  --reservation 00:05:02:8a:14:c2=192.168.1.241 --netboot1-range 192.168.1.240-192.168.1.249 --netboot1-mask 255.255.255.0

# TimeLord (ATP socket 204) & SNTP (UDP 123)
aft time serve --interface en0
aft time query --interface en0
aft time query --sntp-host 127.0.0.1 --sntp-port 123

# MCP Server (auto-attaches to AfterTalkGUI over owner-only mcp.sock, or standalone)
aft mcp
aft mcp --standalone --read-only
aft mcp --standalone --profile core,services,remote --default-interface vmenet0
aft mcp --standalone --transport http --port 8748
```

---

## 4. Protocol Support Matrix

- **AFP Client**: AFP 2.0, 2.1, 2.2, 3.x (UTF-8 filenames, `FPLoginExt`, `FPGetSrvrMsg`, ASP/DSI Attention messages & ASIP 6.2.0 shutdown countdowns, `FPChangePassword`). UAMs: `No User Authent`, `Cleartxt Passwrd`, `Randnum Exchange`, `2-Way Randnum exchange`, `DHCAST128`, `DHX2`.
- **AFP Server**: AFP 2.0, 2.1, 2.2 over EtherTalk/ASP, LToUDP, TashTalk, TCP/DSI (port 548), and P2P, with Bonjour (`_afpovertcp._tcp`) and SLPv1/SLPv2 (UDP 427) advertisement. *(AFP 3.x server mode and Kerberos `Client Krb v2` are not yet supported.)*
- **AppleTalk Core**: EtherTalk Phase 2 (BPF / `AF_PACKET` / rootless `udp://` L2), LocalTalk (TashTalk 1 Mbps USB UART + RTS/CTS & LToUDP `239.192.76.84:1954`), AURP (RFC 1504, UDP 387), AARP, DDP, RTMP, ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`), NBP (`BrRq`/`FwdReq`), AEP, ATP, ASP, ADSP, and live packet dissector.
- **Printing**: PAP client & 5 simultaneous virtual printers (`LaserWriter` DSC 2.0, `ImageWriter` 8-pin + 4-color CMYK + green-bar, `LQ` 24-pin 216 dpi, `DeskWriter` PCL3 modes 0–3, `Color StyleWriter` / `GrayShare` ADSP `Printer Share` v1.1.3 12-opcode RPC `0x00..0x17` with `.swraw` lossless dual-fork spool capture) + RFC 1179 LPR (TCP 515).
- **ANA / ARD (`NetCommander`)**: AppleTalk DDP (socket `0x27`, DDP type `0xAF`, NBP `"MLS 2.0"`) & IPv4 UDP `3283`; discovery (`0x15`→`0x06`), 226 B status (`0x14`→`0x01`), 4-tier auth (`0x7D01`→`0x7D00`: Classic `Hash32`+`"Mike"`, ANA 3.x `Hash32`, ARD 1.2 `"DHEX"` 512-bit DH + MD5 + AES-128-ECB, ARD 1.0 `crypt`+SHA-1), inventory (`0x16`), messages (`0x1E`), Screen Curtain (`0x1F`), open apps (`0x42`), Empty Trash (`0x26`), logout (`0x41`), power (`0x3D`), WoL (`0x1388`), 32×32 RGB555 tile streaming (`0x03`) with 4,001-slot cache + 32-packet ARQ (`0x05`), and `0x20` input.
- **Program Linking**: ADSP (`PPCToolBox`, `IPCListPorts`, `PPCStart`/`PPCWrite`/`PPCRead`/`PPCEnd`, Guest & DES auth) + Mac OS 9 `eppc://` (TCP 3031, COBS-ZPE, PBKDF2-DES/HMAC-SHA1), WASI-safe `AEDesc`/`'aevt'` & `GetAETE` (`'aete'`) codecs.
- **Classic Archives & Media**: MacBinary I/II/III (`.bin`), BinHex 4.0 (`.hqx`), StuffIt Classic & 5 (`.sit`, Methods 0, 1, 2, 3, 13, 15/Arsenic), Classic HFS / Disk Copy 4.2 / APM (`.dsk`, `.img`, `.smi`), ResourceFork, icons, `'snd '`, QuickDraw `'PICT'` v1/v2, and SimpleText `'styl'`.

---

## 5. Project Structure

```text
AfterTalk/
├── Apps/
│   ├── AfterTalk/               # SwiftUI FSKit host app
│   ├── AfterTalkCLI/            # `aft` CLI tool (12 subcommands + interactive REPL)
│   ├── AfterTalkFS/             # macOS 26+ FSKit extension
│   ├── AfterTalkGUI/            # Classic Mac OS 9 Platinum GUI (macOS Metal / Linux SDL3+GL)
│   └── AfterTalkHelper/         # Privileged macOS XPC launchd daemon
├── Libraries/
│   ├── AFPProtocol/             # AFP 2.x/3.x client, DSI & ASP transport
│   ├── AFPFuse/                 # Pure-Swift Linux FUSE 3 /dev/fuse mount driver
│   ├── AFPServer/               # AFP 2.x server (ASP/EtherTalk, LToUDP, TashTalk, TCP/DSI, SLP, P2P ACLs)
│   ├── AFPSession/              # High-level AFP session management
│   ├── AfterTalkClient/         # Shared client services (browser tree, transfers, probing, Keychain)
│   ├── AfterTalkMCP/            # Swift MCP SDK server, Unix socket GUI bridge, Streamable HTTP & approvals
│   ├── AppleNetworkAssistant/   # Authentic ANA 3.6–4.0 / ARD 1.0–1.2 NetCommander client & tile engine
│   ├── AppleTalkCore/           # EtherTalk/AARP/DDP/RTMP/ZIP/NBP/ATP/ADSP/LToUDP/TashTalk/AURP & dissector
│   ├── AppleTalkP2P/            # Serverless P2P Trusted Peers (Trystero/Nostr, hole-punching, remapper)
│   ├── AppleTalkRouter/         # Built-in Phase 2 AppleTalk Internet Router
│   ├── ARAPServer/              # ARAP 1.0/2.0 dial-in server (MNP4, DES auth, AT modem, RouterPort)
│   ├── ClassicMacArchives/      # MacBinary I–III, BinHex 4.0, StuffIt Classic/5, HFS/DC42/APM
│   ├── MacIPGateway/            # MacIP IP-over-AppleTalk gateway (DDP type 22 + userspace NAT)
│   ├── NetBootServer/           # Classic Mac NetBoot (TFTP + BSDP ProxyDHCP + NetBoot 1.0 + AFP shadows)
│   ├── PAPProtocol/             # PAP client & 5 virtual printers + RFC 1179 LPR
│   ├── PPCToolbox/              # Program Linking (ADSP & eppc://), AEDesc & 'aete' codecs
│   ├── Shared/                  # Common networking types
│   └── Utilities/               # MacRoman, AppleDouble, resource fork, icon, snd, PICT & styl decoders
├── Embed/                       # WASI station reactor (AfterTalkEmbed.wasm) & static browser P2P client
├── packaging/arch/              # Arch Linux / Omarchy PKGBUILD, PKGBUILD-bin, .desktop, setcap, icons
├── scripts/                     # Release packaging, validation, Wayland QA, screenshots & vm-lab harness
├── SwiftImGui/                  # Declarative Dear ImGui + authentic Mac OS 9 Platinum CDEF/WDEF
├── Tests/                       # Unit, loopback, MCP & live protocol tests
├── docs/                        # Screenshots & Exhaustive Test Matrix dashboard (docs/test-matrix/)
├── website/                     # Astro Starlight showcase website, guides & llms.txt generator
└── Documentation/               # Authoritative specs, ReverseEngineering/*.md, Testing/ & this REFERENCE.md
```

---

## 6. Testing, VM Lab & Telemetry

```bash
swift test                                        # Swift test suite
python3 -m http.server -d docs/test-matrix 8080   # Local Exhaustive Test Matrix dashboard
python3 -m unittest discover -s scripts/vm-lab    # Validate QEMU VM lab harness & catalog schema
cd website && npm run build                       # Build docs site, llms.txt, llms-full.txt & test-matrix copy
```

- **VM Lab**: Declarative 16-subsystem catalog ([`docs/test-matrix/catalog.json`](../docs/test-matrix/catalog.json)) and pure-Python multi-VM QEMU harness ([`scripts/vm-lab/aft-vm-lab`](../scripts/vm-lab/aft-vm-lab)) targeting System 7.5.5, 7.6.1, Mac OS 8.1 (`q800` m68k) and Mac OS 9.2.2 (`mac99` PPC). Setup guide: [`Documentation/Testing/VM_LAB_SETUP.md`](Testing/VM_LAB_SETUP.md).
- **Reverse-Engineering Specs**: Master binary verification index at [`Documentation/ReverseEngineering/INDEX.md`](ReverseEngineering/INDEX.md).
- **FSKit Setup & Crash Debugging**: See [`AGENTS.md`](../AGENTS.md#fskit-extension-macos-finder-integration).
- **Telemetry & Privacy**: `AfterTalkGUI` sends anonymous launch pings (app version, OS/version, CPU arch; locally SHA-256-hashed random install UUID; zero IPs, usernames, zones, or files) to TelemetryDeck (`https://nom.telemetrydeck.com/v3/com.codebutler/`). Disabled automatically in `DEBUG`, CI, and screenshot captures, and opt-out anytime via **Settings → Application → General** or `DO_NOT_TRACK=1` / `AFTERTALK_NO_TELEMETRY=1`.
