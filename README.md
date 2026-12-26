# AfterTalk

**Modern networking for vintage Macs.** Connect macOS, Linux, Raspberry Pi, and web browsers to Classic Mac OS (System 7.5 – Mac OS 9.2.2) over AppleTalk, AFP, PAP, ANA, NetBoot, ARAP, and HTTP/TLS — all in pure Swift.

**[Website & Documentation](https://codebutler.github.io/AfterTalk/)** · **[Live Test Matrix](https://codebutler.github.io/AfterTalk/test-matrix/)** · **[Releases](https://github.com/codebutler/AfterTalk/releases)** · **[AI / CLI Reference](Documentation/REFERENCE.md)** · **[`llms.txt`](https://codebutler.github.io/AfterTalk/llms.txt)**

![AfterTalk Platinum Finder, Chooser, Floating Toolbar, and Get Info browsing the same volume shown in Mac OS 8.1](docs/screenshots/aftertalk-action.png)

## Why AfterTalk?

Apple removed AppleTalk, AFP 2.x, PAP printing, Apple Network Assistant, and Classic NetBoot from modern macOS. AfterTalk brings the entire Classic Mac networking stack back in a single toolkit — with a period-authentic **Mac OS 9 Platinum GUI**, a scriptable **`aft` CLI**, native **macOS FSKit / Linux FUSE 3** mounts, an **MCP server** for AI agents, and a **WebAssembly** embeddable station.

Every wire protocol is verified against Apple specifications, original Classic Mac OS system extensions, and live 68k & PowerPC VMs in our [Exhaustive Test Matrix](https://codebutler.github.io/AfterTalk/test-matrix/).

## What It Does

| Capability | Highlights | Guide |
| --- | --- | --- |
| **File Sharing & Native Mounts** | Spatial Platinum Finder, AppleShare client & server (AppleTalk + TCP/IP + Bonjour + SLP), macOS FSKit & Linux FUSE 3 mounts, MacBinary/BinHex/StuffIt/HFS image support & Resource Browser | [File Sharing](https://codebutler.github.io/AfterTalk/guides/file-sharing/) |
| **Five Vintage Printers & LPR** | Simultaneous virtual **LaserWriter**, **ImageWriter II** (with classic green-bar paper!), **ImageWriter LQ**, **HP DeskWriter**, **Color StyleWriter**, and **LPR** to PDF/PNG/CUPS — plus printing *to* real vintage hardware | [Vintage Printing](https://codebutler.github.io/AfterTalk/guides/printing/) |
| **Remote Screen Sharing & Scripting** | Authentic **Apple Network Assistant (ANA/ARD)** live screen observe/control, Screen Curtain & inventory over DDP or UDP 3283, plus **Program Linking** (ADSP & `eppc://`) & `GetAETE` scripting dictionaries | [Remote Control](https://codebutler.github.io/AfterTalk/guides/remote-control/) |
| **Modern Web & MacIP** | **Retro HTTP Proxy & TLS 1.3 Bridge** (browse modern HTTPS in IE 4/5 & Netscape, bridge IRC/mail TLS) and **MacIP Gateway** (IPv4 NAT over AppleTalk for MacTCP / Open Transport) | [Modern Web & MacIP](https://codebutler.github.io/AfterTalk/guides/modern-web/) |
| **Routing, P2P & Dial-In** | Built-in Phase 2 multi-zone **AppleTalk Router** (EtherTalk, TashTalk USB LocalTalk, LToUDP, GlobalTalk/AURP), encrypted **Serverless P2P Trusted Peers**, and **ARAP 1.0/2.0** serial/modem/WiModem232 dial-in | [Routing, P2P & Dial-In](https://codebutler.github.io/AfterTalk/guides/routing-and-bridging/) |
| **NetBoot, Time & WebAssembly** | Diskless PowerPC **NetBoot 2.0** (safe ProxyDHCP BSDP + TFTP + AFP shadows), **TimeLord & SNTP** time servers, **WASI** station reactor + browser P2P client, and **MCP Server** (`aft mcp`) | [NetBoot & Time](https://codebutler.github.io/AfterTalk/guides/netboot-and-time/) |

![AfterTalkGUI running natively on Linux Wayland (Sway, SDL3 + OpenGL 3.3) with multi-window Platinum Finder, Chooser, and Get Info](docs/screenshots/aftertalk-linux.png)

## Install & Quick Start

Prebuilt, checksummed releases are available on [GitHub Releases](https://github.com/codebutler/AfterTalk/releases):

### macOS (macOS 14+ GUI/CLI · macOS 26+ FSKit Finder Mounts)
Download the signed & notarized **`AfterTalk-<version>-macOS.dmg`**, drag **AfterTalk.app** to `/Applications`, and follow the built-in **First-Time Setup Assistant**. The bundled `aft` CLI is inside `AfterTalk.app/Contents/MacOS/aft`.

### Linux & Raspberry Pi (Debian 12+, Ubuntu 22.04+, RPi OS Bookworm/Trixie, Arch/Omarchy)
Release packages statically link the Swift runtime (`--static-swift-stdlib`, glibc 2.36+ floor) and configure rootless EtherTalk capabilities (`setcap`) automatically — **no Swift installation required**:

```bash
# Headless Raspberry Pi / Linux appliance (CLI only, zero GUI dependencies)
sudo apt install ./aftertalk-cli_<version>_arm64.deb

# Desktop Linux / Raspberry Pi OS (Platinum GUI + OpenGL ES 3.0 fallback + FUSE 3 + CLI)
sudo apt install ./aftertalk_<version>_amd64.deb

# Arch Linux / Omarchy (from packaging/arch/)
cd packaging/arch && makepkg -si
```

### Quick CLI Examples (`aft`)

```bash
# Discover Classic Macs and printers on your network (or --ltoudp / --serial-device for LocalTalk)
aft talk discover --interface en0 --all

# Share a folder over EtherTalk + TCP/IP simultaneously
aft afp serve --transport ethertalk --interface en0 --tcp --name "AfterTalk" --volume ~/Public:Public

# Host virtual LaserWriter & green-bar ImageWriter II printers saving to PDF/PNG
aft print serve --ltoudp --type laserwriter,imagewriter --green-bar --output-dir ~/Desktop/Prints

# Browse a Classic Mac or capture its live screen via Apple Network Assistant
aft afp connect --host 192.168.1.100 --user eric --password-stdin
aft ana observe --interface en0 --password-stdin --out screen.png "Lab PowerMac G3"
```

### Claude Desktop, Cursor & AI Agents (MCP)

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

### Build From Source (Swift 6.2+)

```bash
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift build                  # Build CLI & libraries (.build/debug/aft)
swift run AfterTalkGUI       # Launch the Platinum GUI (macOS Metal / Linux SDL3+GL)
swift test                   # Run the test suite
```

On macOS, generate the Xcode project (for `AfterTalk.app` / FSKit) from `project.yml` via `xcodegen generate`.

## Documentation & Reference

- **[Documentation Website](https://codebutler.github.io/AfterTalk/)** — Step-by-step guides covering **both AfterTalk and Classic Mac OS** (Chooser, Control Panels, Extensions, Networking) with real screenshots from both sides.
- **[Exhaustive Test Matrix](https://codebutler.github.io/AfterTalk/test-matrix/)** — Live 16-subsystem compatibility dashboard across System 7.5.5, 7.6.1, Mac OS 8.1, Mac OS 9.2.2, macOS, Linux, and WASI (`python3 -m http.server -d docs/test-matrix 8080`).
- **[Technical, CLI & Protocol Reference](Documentation/REFERENCE.md)** — Complete `aft` command/flag reference, REPL commands, packaging details, and repository map.
- **[`llms.txt`](https://codebutler.github.io/AfterTalk/llms.txt) & [`llms-full.txt`](https://codebutler.github.io/AfterTalk/llms-full.txt)** — Machine-readable documentation endpoints for LLMs and coding agents.
- **[WebAssembly Embed (`Embed/README.md`)](Embed/README.md)** — `AfterTalkEmbed.wasm` reactor ABI and static browser P2P client.

## Privacy & Telemetry

`AfterTalkGUI` sends anonymous launch pings (app version, OS/version, CPU arch; locally hashed install UUID; zero IPs, usernames, zones, or files) to [TelemetryDeck](https://telemetrydeck.com/). Disabled automatically in debug, CI, and screenshot runs, and opt-out anytime in **Settings → Application → General** or via `DO_NOT_TRACK=1` / `AFTERTALK_NO_TELEMETRY=1`.

## Contributing & Acknowledgments

Contributions are welcome! Please read [`AGENTS.md`](AGENTS.md) and consult `Documentation/` before implementing protocol changes.

Built with deep gratitude for Apple's *Inside AppleTalk*, the [Netatalk](https://netatalk.io/) project, and the vintage Macintosh, emulation, and GlobalTalk communities.

## License

[MIT License](LICENSE)
