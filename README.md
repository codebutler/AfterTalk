<p align="center">
  <img src="docs/screenshots/aftertalk-icon.png" width="76" height="76" alt="AfterTalk">
</p>

<h1 align="center">AfterTalk</h1>

<p align="center">
  <a href="https://codebutler.github.io/AfterTalk/">Documentation</a> ·
  <a href="docs/REFERENCE.md">Technical reference</a> ·
  <a href="docs/test-matrix/">Compatibility tests</a> ·
  <a href="https://github.com/codebutler/AfterTalk/releases">Releases</a> ·
  <a href="AGENTS.md">Agent Rules</a> ·
  <a href="CONTRIBUTING.md">Contributing</a> ·
  <a href="LICENSE">License</a>
</p>

Everything you need to connect vintage Macs with the modern world. File sharing,
printing, web browsing, remote screen control, and more. Link AppleTalk networks with
friends over the internet. Automate with AI agents and AppleScript.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/aftertalk-action-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/aftertalk-action.png">
    <img src="docs/screenshots/aftertalk-action.png" alt="AfterTalk on macOS showing the live Network Map, a vintage Mac’s hard disk mounted in Finder, Peers Activity, and a live Classic Mac desktop">
  </picture>
</p>

## File sharing

Choose a folder, classic disk image (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`), or
**remote AFP-over-TCP server** (Mac OS X 10.6+, Netatalk, or NAS — bridged directly with
zero host OS mounting) and share it to your vintage Mac or across P2P links. You can also
browse your vintage Mac’s disks in AfterTalk’s classic Platinum windows, in Finder on macOS
26 or later, or in your Linux file manager.

Classic apps keep their icons and the information they need to run. You can unpack nested
archives, browse disk images, inspect resources and 68K code, and save a whole app as a
single file for safekeeping.

Share files with Macs from System 6 through Mac OS 9, Apple A/UX 3.1.1 (including AppleShare
Pro 1.1), early Mac OS X releases (10.0–10.7, including native Time Machine AFP backups via
`_adisk._tcp`), and an Apple IIgs. Schedule incremental AFP pull-backups into timestamped
local snapshots to protect aging vintage Mac drives with full forks and Finder metadata.

[Open a shared disk](docs/REFERENCE.md#afp-client-aft-afp-connect) ·
[Share a folder](docs/REFERENCE.md#afp-server-aft-afp-serve) ·
[Scheduled backups](docs/REFERENCE.md#scheduled-incremental-afp-backups-aft-afp-backup) ·
[Browse on Linux](docs/REFERENCE.md#mounting-afp-volumes-on-linux-fuse-3) ·
[Open in Finder](docs/REFERENCE.md#fskit-extension-macos-26)

## Printing

Print in both directions between vintage Macs and modern computers. Choose a virtual
**LaserWriter**, **ImageWriter II/LQ**, **HP DeskWriter**, or **Color StyleWriter** on
your vintage Mac to save pages as PDF (with optional green-bar tractor-feed paper for
ImageWriter) or forward them straight to a modern printer. You can also send files from
your modern Mac or Linux computer directly to a vintage AppleTalk printer, or share
vintage AppleTalk printers to iOS, iPadOS, macOS, Linux, and Windows over **AirPrint / IPP Everywhere**.

[Set up printing](docs/REFERENCE.md#appletalk-printing-aft-print)

## Remote control

Open your vintage Mac’s screen in a window and use your modern keyboard and mouse to
control it — complete with crisp 1× PNG screenshots, live animated GIF screen recording,
and a **Keys ▾** menu for Classic Mac shortcuts like `Cmd+Shift+3`, Force Quit, and MacsBug.
Send files, chat by text or voice, or broadcast an announcement. To walk a friend through
a task, share your own screen on their Mac. For older Macs, try **Timbuktu Pro**.

Want Finder to list every disk on another Mac? Open the **Script Editor**,
look up the commands Finder understands and run an AppleScript from your modern computer.

[Control a Mac](docs/REFERENCE.md#apple-network-assistant-aft-ana) ·
[Use Timbuktu Pro](docs/REFERENCE.md#timbuktu-pro-remote-control-aft-timbuktu) ·
[Write a script](docs/REFERENCE.md#program-linking--remote-apple-events-aft-ppc)

## Retro web proxy

Open today’s websites in **Netscape** or **Internet Explorer**. AfterTalk fetches pages
on your modern computer and simplifies them for older browsers. You can also revisit a
favorite site as it looked years ago through the **Wayback Machine**.

You can get a Mac online with a serial cable or modem, and connect classic mail and chat
apps to modern services.

[Set up browsing, mail and chat](docs/REFERENCE.md#retro-http-proxy--tls-bridge-aft-proxy) ·
[Get online over AppleTalk](docs/REFERENCE.md#macip-gateway-aft-macip)

## Internet peering

Link your vintage Mac network directly to a friend’s over the internet with a single
invite code — no port forwarding, VPN, or central server required. Their Macs show up
right in your Chooser so you can share files, print across town, or play classic LAN
games like Marathon and Bolo.

Each connection is end-to-end encrypted, with post-quantum cryptography, and isolated:
friends who connect to you can’t reach one another through your computer, and you
control per-folder and per-service access at any time.

[Invite a friend](docs/REFERENCE.md#serverless-p2p-trusted-peers-aft-p2p)

## Installation

Choose a download from [GitHub Releases](https://github.com/codebutler/AfterTalk/releases).
Each release includes checksums so you can verify your download.

- **macOS 26 or later (Apple Silicon & Intel)** — Install with Homebrew (installs **AfterTalk.app** and the `aft` CLI):
  ```sh
  brew install --cask codebutler/tap/aftertalk
  ```
  Or open the signed disk image from GitHub Releases, drag **AfterTalk.app** to
  Applications and follow the **Setup Assistant**. Reopen it from the File menu anytime.
  The command-line tool is inside the app at `AfterTalk.app/Contents/MacOS/aft`.
- **Linux (Debian, Ubuntu, Raspberry Pi OS, Arch & Omarchy)** — Configure the signed APT or
  Pacman repository and install with one command (pass `--cli` for a headless Pi or server):
  ```sh
  curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh
  ```
  Direct `.deb`, `.AppImage`, `.tar.gz` downloads on [GitHub Releases](https://github.com/codebutler/AfterTalk/releases)
  and source `PKGBUILD`s in [`packaging/arch/`](packaging/arch/) are also available.

### Build from source

Build the command-line tool on macOS 15+ or Linux with **Swift 6.4 or later**.

```sh
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift build --product aft
```

On macOS, run `xcodegen generate` and build the AfterTalk scheme in Xcode for the signed
app with Finder support. For the Linux desktop, install the SDL3, OpenGL and libpng
development files, plus FUSE 3 for shared disks.

## AI agents

Ask your AI assistant to find Macs on your network, list the files on a shared disk or
print a document. Start with read-only access if you just want to look around.

AfterTalk works with Claude Desktop, Cursor and Claude Code. The assistant can connect
to the running desktop app or work on its own. To connect with the default permissions,
add this entry to `claude_desktop_config.json` or `.cursor/mcp.json`.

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

See [Connect an assistant](docs/REFERENCE.md#model-context-protocol-server-aft-mcp)
to choose which tools it can use or turn on read-only access. To teach Claude Code,
Codex, Cursor, Gemini CLI, and other agents Classic Mac workflows (including Program
Linking and Remote Control setup), install the official [Agent Skill](skills/aftertalk/SKILL.md):
`npx skills add codebutler/AfterTalk`.

## All features & reference guides

| Capability | Reference |
| --- | --- |
| File sharing (AFP 1.1–3.2 client & server, live shared folders, read-only classic disk images, AFP-over-AppleTalk to AFP-over-TCP proxy volumes, native Time Machine `_adisk._tcp` targets) | [AFP Client](docs/REFERENCE.md#afp-client-aft-afp-connect) · [AFP Server](docs/REFERENCE.md#afp-server-aft-afp-serve) |
| Scheduled incremental AFP backups (timestamped hard-linked snapshots, dual-fork + FinderInfo preservation, JSON manifests, overdue health alerts) | [Scheduled Backups (`aft afp backup`)](docs/REFERENCE.md#scheduled-incremental-afp-backups-aft-afp-backup) |
| Native Finder mounts (macOS FSKit & Linux FUSE 3) | [macOS FSKit](docs/REFERENCE.md#fskit-extension-macos-26) · [Linux FUSE 3](docs/REFERENCE.md#mounting-afp-volumes-on-linux-fuse-3) |
| AppleTalk, LPR & AirPrint printing (virtual & physical printers, AirPrint / IPP 2.0 & IPP Everywhere bridge, LaserWriter Utility) | [AppleTalk Printing (`aft print`)](docs/REFERENCE.md#appletalk-printing-aft-print) |
| Remote control — ANA 4.0 / ARD 1.x (Observe, Control, 1× Screenshot, GIF Recording, Special Keys, Lock, Chat, Copy Items, Quit, Audio Announce/Talk, Share Screen) | [Apple Network Assistant (`aft ana`)](docs/REFERENCE.md#apple-network-assistant-aft-ana) |
| Remote control — Timbuktu Pro 3.0–5.0 (System 7.5+ Observe, Control, 1× Screenshot, GIF Recording, Special Keys, FlashNote, Service 4 Clipboard Sync) | [Timbuktu Pro (`aft timbuktu`)](docs/REFERENCE.md#timbuktu-pro-remote-control-aft-timbuktu) |
| Program Linking, Bidirectional Clipboard Sync, AppleScript Engine & Platinum Script Editor | [Program Linking (`aft ppc`)](docs/REFERENCE.md#program-linking--remote-apple-events-aft-ppc) |
| Retro Web Proxy & TLS Bridge (HTTPS, HTML/CSS rewriting, Wayback, IRC/mail) | [Retro HTTP Proxy & TLS Bridge (`aft proxy`)](docs/REFERENCE.md#retro-http-proxy--tls-bridge-aft-proxy) |
| MacIP Gateway (IPv4 over AppleTalk for MacTCP & Open Transport, with NAT or directly on your network) | [MacIP Gateway (`aft macip`)](docs/REFERENCE.md#macip-gateway-aft-macip) |
| Internet Peering / Trusted Peers (serverless encrypted P2P AppleTalk with automatic safe local LAN bridging, low-latency game DDP priority & Web Demo `wasm0` peering) | [Serverless P2P Trusted Peers (`aft p2p`)](docs/REFERENCE.md#serverless-p2p-trusted-peers-aft-p2p) |
| Headless Daemon & Remote Management (multi-service `aft daemon`, `aftadmin1…` pairing, Browser Admin `/admin/`, `aft mcp --remote`, protocol tunnels & direct LAN HTTPS/WSS) | [Headless Daemon & Remote Control (`aft daemon`)](docs/REFERENCE.md#headless-daemon--remote-management-aft-daemon) |
| Live Network Map & Chooser (vintage Mac & printer icons, live TX/RX LEDs & direct `Node A → Node B` packet pulses, drag-and-drop upload/print/share, LAN game lobbies, Remote Computer Get Info `⌘I`), zones, AEP ping & Packet Monitor | [AppleTalk Operations (`aft talk`)](docs/REFERENCE.md#appletalk-operations-aft-talk) |
| AppleTalk Phase 1 ↔ Phase 2 Router (EtherTalk, UDP Ethernet / QEMU, LToUDP, TashTalk, AURP), with a firewall for old Macs | [AppleTalk Router (`aft router`)](docs/REFERENCE.md#built-in-appletalk-router-aft-router) |
| Dial-In Server (ARAP 1.0/2.0 & PPP with auto-detection) | [ARAP & PPP Dial-In (`aft talk arap`)](docs/REFERENCE.md#appletalk-operations-aft-talk) |
| Classic Mac & Apple II NetBoot Server (PowerPC BSDP/TFTP/AFP + Apple IIgs/IIe `a2boot` ATP & AFP 1.1/2.0) | [Classic Mac & Apple II NetBoot (`aft netboot`)](docs/REFERENCE.md#classic-mac-netboot-server-aft-netboot) |
| Chat rooms for classic Macs, with our own AfterTalk Chat for System 6 to Mac OS 9 or with GlobalTalk Chat, and a Lobby that linked friends share | [Chat Rooms (`aft chat`)](docs/REFERENCE.md#chat-rooms-aft-chat) |
| Network Time Server (TimeLord & SNTP/NTP) | [Network Time Server (`aft time`)](docs/REFERENCE.md#network-time-server-aft-time) |
| Classic Mac Archives, Recursive Unpacker, HFS Disk Images, ResEdit Resource Viewer & 68K Disassembler (`.bin`, `.hqx`, `.sit`, `.zip`, `.dsk`/`.img`/`.smi`, `DLOG`/`DITL`, `MENU`, `CURS`/`PAT `, `cicn`, `NFNT`, `clut`, `CODE` 68K, `PICT`, `PNTG`, `STAK`, `snd `, `styl`) | [Classic Mac Archives & Resources (`aft mac`)](docs/REFERENCE.md#classic-mac-archives-disk-images--resources-aft-mac) · [Recursive AFP Unpack (`aft afp unpack`)](docs/REFERENCE.md#afp-client-aft-afp-connect) |
| AI Agents / MCP Server (`aft mcp`) | [Model Context Protocol Server (`aft mcp`)](docs/REFERENCE.md#model-context-protocol-server-aft-mcp) |
| Channel-Aware Auto-Updates (`aft update`, Sparkle 2, APT/Pacman/AppImage) | [Auto-Updates & Release Automation](docs/REFERENCE.md#channel-aware-auto-updates--release-automation) |
| WebAssembly Browser App, Virtual LAN Demo & Embed (live Platinum app + Classic Mac emulators on an in-browser AppleTalk LAN, plus WASI embed & browser P2P) | [WebAssembly Browser App & Virtual LAN Demo](docs/REFERENCE.md#webassembly-browser-app-webgl2) · [WebAssembly Embed (`docs/WASM_EMBED.md`)](docs/WASM_EMBED.md) |
| Full Technical, CLI, REPL, Protocol & Packaging Reference | [Technical, CLI & Protocol Reference](docs/REFERENCE.md) |

## Development

- [`Sources/`](Sources/) contains the Swift libraries, app, command-line tools and browser support.
- [`Packages/SwiftImGui/`](Packages/SwiftImGui/) draws the classic Mac windows and controls.
- [`scripts/`](scripts/) contains the build, packaging and test tools.
- [`docs/`](docs/) includes screenshots, research notes and the [full technical reference](docs/REFERENCE.md).

Run `swift test` for the Swift test suite. For Classic Mac VM verification, see
[VM Lab Setup](docs/testing/VM_LAB_SETUP.md), the [Compatibility tests](docs/test-matrix/),
and [`AGENTS.md`](AGENTS.md).

## Privacy & telemetry

Release builds of the AfterTalk desktop app and long-running headless `aft` servers send
one anonymous ping at launch and one heartbeat every 24 hours while running (app version,
OS/version, CPU architecture, desktop vs. headless server mode, locally hashed install
UUID — zero IPs, usernames, zones, or files) to TelemetryDeck; short-lived one-shot `aft`
commands never send telemetry. Release builds also send anonymized crash reports to Sentry
on macOS and Linux with paths, IP addresses, AppleTalk names/zones, peer IDs, and CLI
arguments scrubbed before sending. Both are disabled automatically in debug, CI, and
screenshot runs, and can be toggled independently in **Settings → Application → General**
or disabled via `DO_NOT_TRACK=1`, `AFTERTALK_NO_TELEMETRY=1`, or
`AFTERTALK_NO_CRASH_REPORTS=1`.
See [Telemetry & Privacy](docs/REFERENCE.md#telemetry--privacy).

## License

[MIT License](LICENSE)

**Third-party notices:**

- **Dear ImGui** (`Packages/SwiftImGui/Sources/CImGui/imgui/`) — MIT License, Copyright (c) 2014–2025 Omar Cornut.
- **Fluent emoji** (`Emoji.pictures`, the small pictures of emoji) — MIT License, Copyright (c) Microsoft Corporation, and their names from **gemoji** — MIT License, Copyright (c) 2019 GitHub, Inc. and (c) 2014 Titus Wormer. Full text in [`classic/NOTICES.txt`](classic/NOTICES.txt).
- **libdatachannel** and **libjuice** — Mozilla Public License 2.0, **usrsctp** — BSD 3-Clause, and **plog** — MIT License. Full texts in [`Packages/CLibDataChannel/LICENSES/`](Packages/CLibDataChannel/LICENSES/).
- **Web demo only:** **BusyBox** — [GNU General Public License 2](scripts/wasm/demo/vendor/busybox/LICENSE), **Ghostty terminal** — [MIT License](scripts/wasm/demo/vendor/ghostty/LICENSE), and the **noble** cryptography libraries — [MIT License](scripts/wasm/crypto/LICENSE.noble).
- **Swift Package dependencies** (`Package.swift`) — `swift-argument-parser`, `swift-log`, `swift-nio`, `swift-nio-ssl`, `swift-crypto`, `SwiftSoup`, `swift-sdk`, `swift-binary-parsing`, `linenoise-swift`, and `Sparkle` (macOS DMG builds only) are governed by their respective licenses.
