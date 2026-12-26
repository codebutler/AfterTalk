# AfterTalk

AfterTalk connects modern macOS and Linux computers to vintage Macs running Classic Mac OS
(System 7.5 through Mac OS 9.2.2). Share files with resource forks intact, host or print to
vintage AppleTalk printers, view and control Classic Mac screens, and browse modern HTTPS
websites from vintage browsers — all in pure Swift.

[CLI & Protocol Reference](Documentation/REFERENCE.md) ·
[Test Matrix](docs/test-matrix/) ·
[Releases](https://github.com/codebutler/AfterTalk/releases) ·
[Agent Rules](AGENTS.md) ·
[License](LICENSE)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/finder-dark.png">
  <img src="docs/screenshots/finder-light.png" width="620" alt="Macintosh HD open in AfterTalk’s Platinum Finder icon view">
</picture>

## File sharing

AfterTalk is an AppleShare client and server speaking AFP over AppleTalk (EtherTalk,
LocalTalk over UDP, TashTalk USB, AURP) and TCP/IP. Browse shared disks in **AfterTalkGUI**
(Mac OS 9 Platinum Finder and Chooser), script transfers with the `aft` CLI, or mount volumes
natively using **FSKit** on macOS 26+ and **FUSE 3** on Linux.

Files and applications transfer with their resource forks, icons, and Finder information
preserved. AfterTalk also decodes MacBinary (`.bin`), BinHex (`.hqx`), and StuffIt (`.sit`)
archives, exports files as MacBinary III, and browses Classic HFS disk images (`.dsk`,
`.img`, `.smi`).

[AFP client](Documentation/REFERENCE.md#afp-client-aft-afp-connect) ·
[AFP server](Documentation/REFERENCE.md#afp-server-aft-afp-serve) ·
[Linux FUSE 3 mounts](Documentation/REFERENCE.md#mounting-afp-volumes-on-linux-fuse-3) ·
[macOS FSKit mounts](Documentation/REFERENCE.md#fskit-extension-macos-26)

<img src="docs/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-mounted-sys761.png" width="620" alt="An AfterTalk shared volume mounted and open in System 7.6.1 Finder">

## Printing

Host virtual AppleTalk printers simultaneously — **LaserWriter**, **ImageWriter II** (with
optional green-bar tractor-feed paper), **ImageWriter LQ**, **HP DeskWriter**, and **Color
StyleWriter** — plus RFC 1179 **LPR**, saving jobs as PDF, PNG, or raw spool files or
forwarding them to a local CUPS printer. You can also discover real vintage AppleTalk
printers, check PAP status, and print PostScript, PDF, text, or images directly to them.

[AppleTalk Printing (`aft print`)](Documentation/REFERENCE.md#appletalk-printing-aft-print)

## Remote control

Discover, observe, and control Classic Mac and Mac OS X screens using **Apple Network
Assistant (ANA 3.6–4.0)** and **Apple Remote Desktop (ARD 1.0–1.2)** over AppleTalk DDP or
IPv4 UDP 3283. Inspect hardware and software inventory, send messages, lock screens with
Screen Curtain, or trigger remote admin and power actions.

AfterTalk also implements **Program Linking** (PPC Toolbox over ADSP and Mac OS 9 `eppc://`
over TCP 3031) to list linkable applications, inspect live `GetAETE` scripting dictionaries,
and send Remote Apple Events.

[Apple Network Assistant (`aft ana`)](Documentation/REFERENCE.md#apple-network-assistant-aft-ana) ·
[Program Linking (`aft ppc`)](Documentation/REFERENCE.md#program-linking--remote-apple-events-aft-ppc)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/chooser-dark.png">
  <img src="docs/screenshots/chooser-light.png" width="620" alt="AfterTalk Chooser showing AppleShare, Printers, Remote Control, and three servers in the Engineering zone">
</picture>

## Retro web proxy

Browse modern HTTPS websites from vintage Mac browsers such as Internet Explorer 4/5 and
Netscape using the built-in **Retro HTTP Proxy** (`passthrough`, `retro` HTML/CSS rewriting
and image transcoding, or `wayback` modes). Pair it with the **Retro TLS Bridge** to connect
plaintext Classic Mac IRC, IMAP, POP3, SMTP, and NNTP clients to TLS 1.3 servers, and the
**MacIP Gateway** to give MacTCP and Open Transport Macs IPv4 NAT over AppleTalk.

[Retro HTTP Proxy & TLS Bridge (`aft proxy`)](Documentation/REFERENCE.md#retro-http-proxy--tls-bridge-aft-proxy) ·
[MacIP Gateway (`aft macip`)](Documentation/REFERENCE.md#macip-gateway-aft-macip)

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

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/aftertalk-linux-dark.png">
  <img src="docs/screenshots/aftertalk-linux.png" width="620" alt="AfterTalkGUI running natively on Linux Wayland (Sway, SDL3 and OpenGL 3.3) with Platinum Finder, Chooser, and Get Info">
</picture>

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
`AfterTalkGUI` over an owner-only Unix socket or falls back to standalone headless mode. Add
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

See [Model Context Protocol Server](Documentation/REFERENCE.md#model-context-protocol-server-aft-mcp)
for tool profiles, read-only mode, and Streamable HTTP.

## More features & reference guides

| Capability | Reference |
| --- | --- |
| AppleTalk discovery, zones, AEP ping & live packet dissector | [AppleTalk Operations (`aft talk`)](Documentation/REFERENCE.md#appletalk-operations-aft-talk) |
| Phase 2 AppleTalk Router bridging EtherTalk, LocalTalk (LToUDP / TashTalk) & AURP | [AppleTalk Router (`aft router`)](Documentation/REFERENCE.md#built-in-appletalk-router-aft-router) |
| Encrypted peer-to-peer AppleTalk over the Internet without port forwarding | [Serverless P2P Trusted Peers (`aft p2p`)](Documentation/REFERENCE.md#serverless-p2p-trusted-peers-aft-p2p) |
| Apple Remote Access 1.0/2.0 dial-in over serial, modem, or WiModem232 TCP | [ARAP Dial-In (`aft talk arap`)](Documentation/REFERENCE.md#appletalk-operations-aft-talk) |
| Diskless NetBoot for New World PowerPC Macs (ProxyDHCP BSDP + TFTP + AFP) | [Classic Mac NetBoot (`aft netboot`)](Documentation/REFERENCE.md#classic-mac-netboot-server-aft-netboot) |
| Classic Mac clock sync via AppleTalk TimeLord and local SNTP/NTP | [Network Time Server (`aft time`)](Documentation/REFERENCE.md#network-time-server-aft-time) |
| Inspect, encode, or extract `.bin`, `.hqx`, `.sit`, HFS disk images, resources & icons | [Classic Mac Archives & Resources (`aft mac`)](Documentation/REFERENCE.md#classic-mac-archives-disk-images--resources-aft-mac) |
| Embed an AppleTalk/AFP station in WebAssembly (WASI) or a browser P2P client | [WebAssembly Embed (`Embed/README.md`)](Embed/README.md) |
| Full CLI, interactive REPL, supported protocols, packaging & repository layout | [Technical, CLI & Protocol Reference](Documentation/REFERENCE.md) |

## Development

- [`Apps/`](Apps/) — `aft` CLI (`AfterTalkCLI`), Platinum GUI (`AfterTalkGUI`), FSKit extension (`AfterTalkFS`), and XPC helper (`AfterTalkHelper`).
- [`Libraries/`](Libraries/) — shared protocol, transport, server, archive, and MCP libraries.
- [`Embed/`](Embed/) — WASI station reactor (`AfterTalkEmbed.wasm`) and static browser P2P client.
- [`Documentation/`](Documentation/) — protocol specs, reverse-engineering notes, and the [full technical reference](Documentation/REFERENCE.md).

Run `swift test` for the Swift test suite. For Classic Mac VM verification, see
[VM Lab Setup](Documentation/Testing/VM_LAB_SETUP.md), the [Test Matrix](docs/test-matrix/),
and [`AGENTS.md`](AGENTS.md).

## Privacy & telemetry

`AfterTalkGUI` sends anonymous launch pings (app version, OS/version, CPU architecture,
locally hashed install UUID — zero IPs, usernames, zones, or files) to TelemetryDeck in
release builds. Disabled automatically in debug, CI, and screenshot runs, and opt-out anytime
in **Settings → Application → General** or via `DO_NOT_TRACK=1` / `AFTERTALK_NO_TELEMETRY=1`.
See [Telemetry & Privacy](Documentation/REFERENCE.md#telemetry--privacy).

## License

[MIT License](LICENSE)
