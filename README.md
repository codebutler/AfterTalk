# AfterTalk

AfterTalk connects modern macOS and Linux computers to vintage Macs and Apple IIgs systems
spanning **System 6.0.x & Apple IIgs** through **System 7.5–Mac OS 9.2.2** and **Mac OS X
10.0–10.6**. Share files with resource forks intact, connect with friends over encrypted
peer-to-peer AppleTalk, host or print to vintage printers, view and control Classic Mac
screens, and browse modern HTTPS websites from vintage browsers — all in pure Swift.

[CLI & Protocol Reference](docs/REFERENCE.md) ·
[Test Matrix](docs/test-matrix/) ·
[Releases](https://github.com/codebutler/AfterTalk/releases) ·
[Agent Rules](AGENTS.md) ·
[License](LICENSE)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/aftertalk-action-dark.png">
  <img src="docs/screenshots/aftertalk-action.png" alt="AfterTalk on macOS showing the unified AfterTalk main window, Peers Activity, Macintosh HD Finder, Disk Copy Info, and Platinum Remote Control viewing a live Mac OS 9.2.2 desktop">
</picture>

## File sharing

AfterTalk is an AppleShare client and server speaking **AFP 1.1** (System 6.0.x & Apple IIgs
with `ProDOS Info`), **AFP 2.x** (System 7.5–Mac OS 9.2.2), and **AFP 3.0/3.1/3.2** (Mac OS X
10.0–10.6 with `DHX2`, UTF-8 long names, and >2 GB 64-bit ops) over AppleTalk (EtherTalk,
LocalTalk over UDP, TashTalk USB, AURP) and TCP/IP, with live shared-folder editing. Browse
shared disks in **AfterTalk** (Mac OS 9 Platinum Finder and Chooser), script transfers with
the `aft` CLI, or mount volumes natively using **FSKit** on macOS 26+ and **FUSE 3** on Linux.

Files and applications transfer with their resource forks, icons, and Finder information
preserved. AfterTalk also decodes MacBinary (`.bin`), BinHex (`.hqx`), and StuffIt (`.sit`)
archives, exports files as MacBinary III, and browses Classic HFS disk images (`.dsk`,
`.img`, `.smi`).

[AFP client](docs/REFERENCE.md#afp-client-aft-afp-connect) ·
[AFP server](docs/REFERENCE.md#afp-server-aft-afp-serve) ·
[Linux FUSE 3 mounts](docs/REFERENCE.md#mounting-afp-volumes-on-linux-fuse-3) ·
[macOS FSKit mounts](docs/REFERENCE.md#fskit-extension-macos-26)

## Printing

Host virtual AppleTalk printers simultaneously — **LaserWriter**, **ImageWriter II** (with
optional green-bar tractor-feed paper), **ImageWriter LQ**, **HP DeskWriter**, and **Color
StyleWriter** — plus RFC 1179 **LPR**, saving jobs as PDF, PNG, or raw spool files or
forwarding them to a local CUPS printer. You can also discover real vintage AppleTalk
printers, check PAP status, and print PostScript, PDF, text, or images directly to them.

[AppleTalk Printing (`aft print`)](docs/REFERENCE.md#appletalk-printing-aft-print)

## Remote control

Discover, observe, and control Classic Mac and Mac OS X screens using the full **Apple Network
Assistant (ANA 3.6–4.0)** / **ARD 1.0–1.2** suite over AppleTalk DDP or IPv4 UDP 3283 —
Observe, Control, Screen Curtain, Send Message, real-time two-way **Text Chat**, **Copy
Items** (dual-fork push & Copy and Open), **Quit Applications**, **Audio Announce & Two-Way
Voice Talk**, and **Share Screen** — alongside **Timbuktu Pro 3.0–5.0** over AppleTalk
ATP/ADSP or TCP/IP (UDP 407) for System 7.5+ Observe, Control, and FlashNotes.

AfterTalk also implements **Program Linking** (PPC Toolbox over ADSP and Mac OS 9 `eppc://`
over TCP 3031) with live `GetAETE` scripting dictionaries, Remote Apple Events, and a
pure-Swift **AppleScript interpreter & syntax-highlighted Platinum Script Editor**.

[Apple Network Assistant (`aft ana`)](docs/REFERENCE.md#apple-network-assistant-aft-ana) ·
[Timbuktu Pro (`aft timbuktu`)](docs/REFERENCE.md#timbuktu-pro-remote-control-aft-timbuktu) ·
[Program Linking (`aft ppc`)](docs/REFERENCE.md#program-linking--remote-apple-events-aft-ppc)

## Retro web proxy

Browse modern HTTPS websites from vintage Mac browsers such as Internet Explorer 4/5 and
Netscape using the built-in **Retro HTTP Proxy** (`passthrough`, `retro` HTML/CSS rewriting
and image transcoding, or `wayback` modes). Pair it with the **Retro TLS Bridge** to connect
plaintext Classic Mac IRC, IMAP, POP3, SMTP, and NNTP clients to TLS 1.3 servers, and the
**MacIP Gateway** to give MacTCP and Open Transport Macs IPv4 NAT over AppleTalk.

[Retro HTTP Proxy & TLS Bridge (`aft proxy`)](docs/REFERENCE.md#retro-http-proxy--tls-bridge-aft-proxy) ·
[MacIP Gateway (`aft macip`)](docs/REFERENCE.md#macip-gateway-aft-macip)

## Easy peering

Connect AfterTalk hosts and bridged Classic Macs with friends over the Internet without port
forwarding or a central server. Each host uses a persistent Ed25519/X25519 identity (`aft1…`
peer codes and single-use invite links) with mutual-consent approval, per-peer permissions
(AppleShare, Printing, local LAN Bridge, and per-folder access controls), strict pairwise
isolation (no peer-to-peer transit), and automatic AppleTalk network-number remapping when
two LANs share the same range.

[Serverless P2P Trusted Peers (`aft p2p`)](docs/REFERENCE.md#serverless-p2p-trusted-peers-aft-p2p)

## Installation

Prebuilt, checksummed releases are published on [GitHub Releases](https://github.com/codebutler/AfterTalk/releases):

- **macOS (14+ GUI/CLI · 26+ FSKit):** Download the signed and notarized
  `AfterTalk-<version>-macOS.dmg`, drag **AfterTalk.app** to `/Applications`, and follow the
  first-time **Setup Assistant** (re-open anytime via **File → Setup Assistant…**). The
  bundled CLI lives at `AfterTalk.app/Contents/MacOS/aft`.
- **Headless Linux & Raspberry Pi (`arm64` / `amd64`):** Statically linked Swift runtime
  (`glibc 2.36+`, runs on Raspberry Pi OS Bookworm & Trixie, Debian 12+, Ubuntu
  22.04+/24.04+) with zero GUI dependencies and automatic `setcap` for rootless EtherTalk:
  ```sh
  sudo apt install ./aftertalk-cli_<version>_arm64.deb
  ```
- **Desktop Linux & Raspberry Pi OS (`amd64` / `arm64`):** Platinum GUI (SDL3 + OpenGL 3.3,
  automatic OpenGL ES 3.0 fallback on Pi 4/5, native Wayland), FUSE 3 mounts, and `aft` CLI:
  ```sh
  sudo apt install ./aftertalk_<version>_amd64.deb
  ```
- **Arch Linux & Omarchy (`x86_64` / `aarch64`):** Build and install from [`packaging/arch/`](packaging/arch/):
  ```sh
  cd packaging/arch && makepkg -si
  ```

### Build from source

Requires **Swift 6.2+** on macOS 14+ or Linux (Linux GUI also requires SDL3, OpenGL, and
`libpng` development files; install `fuse3` for Linux mounts):

```sh
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift run AfterTalkGUI       # Launch the Platinum GUI
swift build --product aft    # Build only the headless CLI (.build/debug/aft)
```

On macOS, generate `AfterTalk.xcodeproj` from `project.yml` via `xcodegen generate` to build
the signed FSKit app bundle.

## AI agents (MCP)

`aft mcp` exposes discovery, file transfers, printing, remote screen control, and managed
background services to Claude Desktop, Cursor, and Claude Code. It auto-attaches to a running
AfterTalk desktop app over an owner-only Unix socket or falls back to standalone headless mode. Add
to `claude_desktop_config.json` or `.cursor/mcp.json`:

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

See [Model Context Protocol Server](docs/REFERENCE.md#model-context-protocol-server-aft-mcp)
for tool profiles, read-only mode, and Streamable HTTP.

## All features & reference guides

| Capability | Reference |
| --- | --- |
| File sharing (AFP 1.1–3.2 client & server, live shared folders) | [AFP Client](docs/REFERENCE.md#afp-client-aft-afp-connect) · [AFP Server](docs/REFERENCE.md#afp-server-aft-afp-serve) |
| Native Finder mounts (macOS FSKit & Linux FUSE 3) | [macOS FSKit](docs/REFERENCE.md#fskit-extension-macos-26) · [Linux FUSE 3](docs/REFERENCE.md#mounting-afp-volumes-on-linux-fuse-3) |
| AppleTalk & LPR printing (virtual & physical printers) | [AppleTalk Printing (`aft print`)](docs/REFERENCE.md#appletalk-printing-aft-print) |
| Remote control — ANA 4.0 / ARD 1.x (Observe, Control, Lock, Chat, Copy Items, Quit, Audio Announce/Talk, Share Screen) | [Apple Network Assistant (`aft ana`)](docs/REFERENCE.md#apple-network-assistant-aft-ana) |
| Remote control — Timbuktu Pro 3.0–5.0 (System 7.5+ Observe, Control, FlashNote) | [Timbuktu Pro (`aft timbuktu`)](docs/REFERENCE.md#timbuktu-pro-remote-control-aft-timbuktu) |
| Program Linking, AppleScript Engine & Platinum Script Editor | [Program Linking (`aft ppc`)](docs/REFERENCE.md#program-linking--remote-apple-events-aft-ppc) |
| Retro Web Proxy & TLS Bridge (HTTPS, HTML/CSS rewriting, Wayback, IRC/mail) | [Retro HTTP Proxy & TLS Bridge (`aft proxy`)](docs/REFERENCE.md#retro-http-proxy--tls-bridge-aft-proxy) |
| MacIP Gateway (IPv4 NAT over AppleTalk for MacTCP & Open Transport) | [MacIP Gateway (`aft macip`)](docs/REFERENCE.md#macip-gateway-aft-macip) |
| Easy Peering / Trusted Peers (serverless encrypted P2P AppleTalk) | [Serverless P2P Trusted Peers (`aft p2p`)](docs/REFERENCE.md#serverless-p2p-trusted-peers-aft-p2p) |
| AppleTalk discovery, zones, AEP ping & Packet Monitor | [AppleTalk Operations (`aft talk`)](docs/REFERENCE.md#appletalk-operations-aft-talk) |
| Phase 2 AppleTalk Router (EtherTalk, LToUDP, TashTalk, AURP) | [AppleTalk Router (`aft router`)](docs/REFERENCE.md#built-in-appletalk-router-aft-router) |
| Dial-In Server (ARAP 1.0/2.0 & PPP with auto-detection) | [ARAP & PPP Dial-In (`aft talk arap`)](docs/REFERENCE.md#appletalk-operations-aft-talk) |
| Classic Mac NetBoot Server (BSDP + TFTP + AFP) | [Classic Mac NetBoot (`aft netboot`)](docs/REFERENCE.md#classic-mac-netboot-server-aft-netboot) |
| Network Time Server (TimeLord & SNTP/NTP) | [Network Time Server (`aft time`)](docs/REFERENCE.md#network-time-server-aft-time) |
| Classic Mac Archives, HFS Disk Images & Resources (`.bin`, `.hqx`, `.sit`, `.dsk`/`.img`) | [Classic Mac Archives & Resources (`aft mac`)](docs/REFERENCE.md#classic-mac-archives-disk-images--resources-aft-mac) |
| AI Agents / MCP Server (`aft mcp`) | [Model Context Protocol Server (`aft mcp`)](docs/REFERENCE.md#model-context-protocol-server-aft-mcp) |
| WebAssembly Embed (WASI AppleTalk/AFP station & browser P2P client) | [WebAssembly Embed (`docs/WASM_EMBED.md`)](docs/WASM_EMBED.md) |
| Full Technical, CLI, REPL, Protocol & Packaging Reference | [Technical, CLI & Protocol Reference](docs/REFERENCE.md) |

## Development

- [`Sources/`](Sources/) — Swift library targets, `aft` CLI (`AfterTalkCLI`), Platinum GUI (`AfterTalkGUI`), FSKit extension (`AfterTalkFS`), XPC helper (`AfterTalkHelper`), and WASI embed (`AfterTalkEmbed`, `AfterTalkEmbedKit`).
- [`Packages/SwiftImGui/`](Packages/SwiftImGui/) — declarative Dear ImGui + Mac OS 9 Platinum CDEF/WDEF & native multi-window package.
- [`scripts/`](scripts/) — release packaging, Wayland verification, WASM build/test/web harness (`scripts/build-wasm.sh`, `scripts/wasm/`), VM lab, and helper scripts.
- [`docs/`](docs/) — protocol specs, reverse-engineering notes, screenshots, test matrix, and the [full technical reference](docs/REFERENCE.md).

Run `swift test` for the Swift test suite. For Classic Mac VM verification, see
[VM Lab Setup](docs/Testing/VM_LAB_SETUP.md), the [Test Matrix](docs/test-matrix/),
and [`AGENTS.md`](AGENTS.md).

## Privacy & telemetry

The AfterTalk desktop app sends anonymous launch pings (app version, OS/version, CPU architecture,
locally hashed install UUID — zero IPs, usernames, zones, or files) to TelemetryDeck in
release builds. Disabled automatically in debug, CI, and screenshot runs, and opt-out anytime
in **Settings → Application → General** or via `DO_NOT_TRACK=1` / `AFTERTALK_NO_TELEMETRY=1`.
See [Telemetry & Privacy](docs/REFERENCE.md#telemetry--privacy).

## License

[MIT License](LICENSE)

**Third-party notices:**

- **Dear ImGui** (`Packages/SwiftImGui/Sources/CImGui/imgui/`) — MIT License, Copyright (c) 2014–2025 Omar Cornut.
- **Swift Package dependencies** (`Package.swift`) — `swift-argument-parser`, `swift-log`, `swift-nio`, `swift-nio-ssl`, `swift-crypto`, `SwiftSoup`, `swift-sdk`, `swift-binary-parsing`, and `linenoise-swift` are governed by their respective licenses.
