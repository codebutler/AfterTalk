# AfterTalk

AfterTalk connects macOS and Linux computers to Macs running System 7 through Mac OS 9. Share a folder with a PowerBook, mount a Quadra’s hard disk in Finder, or print a SimpleText document to a PDF — all in pure Swift.

[CLI & Protocol Reference](Documentation/REFERENCE.md) · [Test Matrix](docs/test-matrix/) · [Releases](https://github.com/codebutler/AfterTalk/releases) · [Agent Rules](AGENTS.md) · [License](LICENSE)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/finder-dark.png">
  <img src="docs/screenshots/finder-light.png" width="620" alt="Macintosh HD open in AfterTalk’s Platinum Finder icon view">
</picture>

## File sharing

AfterTalk is an AppleShare client and server speaking AFP over AppleTalk and TCP/IP.
Open a Classic Mac’s shared disks in **AfterTalkGUI** (Mac OS 9 Platinum Finder and Chooser),
or mount them natively with **FSKit** on macOS 26+ or **FUSE 3** on Linux.

Applications copy with their resource forks, icons, and Finder information intact.
AfterTalk decodes MacBinary (`.bin`), BinHex (`.hqx`), and StuffIt (`.sit`) archives,
exports files as MacBinary III before storing them on filesystems that drop Mac metadata,
and browses Classic HFS disk images (`.dsk`, `.img`, `.smi`).

[AFP client](Documentation/REFERENCE.md#afp-client-aft-afp-connect) · [AFP server](Documentation/REFERENCE.md#afp-server-aft-afp-serve) · [Linux FUSE 3 mounts](Documentation/REFERENCE.md#mounting-afp-volumes-on-linux-fuse-3) · [macOS FSKit mounts](Documentation/REFERENCE.md#fskit-extension-macos-26)

## Try a read-only share

On a private Ethernet network, create a folder with a few test files.
Replace `en0` with the interface connected to your Classic Mac
(raw EtherTalk may require `sudo` or `setcap`; LToUDP and TCP/IP need no elevated privileges).

```sh
mkdir -p "$HOME/Exchange"
aft afp serve --interface en0 --name Studio --read-only \
  --volume "$HOME/Exchange:Exchange"
```

1. On the Classic Mac, select **Ethernet** in the **AppleTalk** control panel.
2. Open **Apple menu → Chooser → AppleShare**.
3. Select **Studio**, connect as **Guest**, and open **Exchange**.
4. Copy a file to the Mac. Eject the network disk and press Control-C on the host.

<img src="docs/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-mounted-sys761.png" width="620" alt="A shared AfterTalk volume mounted and open in System 7.6.1 Finder">

## Browse a Classic Mac

Turn on **Sharing Setup** (System 7) or **File Sharing** (Mac OS 8 or 9) and grant your
account access to a folder. Open **Chooser → AppleShare** in AfterTalkGUI and pick the Mac,
or discover it from a terminal:

```sh
aft talk discover --interface en0
```

For an AFP server with TCP/IP enabled, pass its IP address and account name and supply the
password on standard input:

```sh
aft afp connect --host 192.168.1.50 --user alex --password-stdin --list-volumes
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/chooser-dark.png">
  <img src="docs/screenshots/chooser-light.png" width="620" alt="AfterTalk Chooser showing three Classic Mac file servers in the Engineering zone">
</picture>

## Install & get started

Prebuilt, checksummed releases are published on [GitHub Releases](https://github.com/codebutler/AfterTalk/releases):

- **macOS (14+ GUI/CLI · 26+ FSKit):** Download the signed and notarized `AfterTalk-<version>-macOS.dmg`,
  drag **AfterTalk.app** to `/Applications`, and follow the first-time **Setup Assistant**
  (re-open anytime via **File → Setup Assistant…**). The bundled CLI lives at
  `AfterTalk.app/Contents/MacOS/aft`.
- **Headless Linux & Raspberry Pi (`arm64` / `amd64`):** Static Swift runtime (`glibc 2.36+`,
  runs on Raspberry Pi OS Bookworm & Trixie, Debian 12+, Ubuntu 22.04+/24.04+) with zero GUI
  dependencies and automatic `setcap` for rootless EtherTalk:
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

Requires **Swift 6.2+** on macOS 14+ or Linux (Linux GUI also requires SDL3, OpenGL, and `libpng` development files; install `fuse3` for Linux mounts):

```sh
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift run AfterTalkGUI       # Launch the Platinum GUI
swift build --product aft    # Build only the headless CLI (.build/debug/aft)
```

On macOS, generate `AfterTalk.xcodeproj` from `project.yml` via `xcodegen generate` to build the signed FSKit app bundle.

## AI agents (MCP)

`aft mcp` exposes AfterTalk’s discovery, file transfers, printing, remote screen control, and background services to Claude Desktop, Cursor, and Claude Code (auto-attaching to a running `AfterTalkGUI` or falling back to headless mode). Add to `claude_desktop_config.json` or `.cursor/mcp.json`:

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

See [Model Context Protocol Server](Documentation/REFERENCE.md#model-context-protocol-server-aft-mcp) for profiles, read-only mode, and Streamable HTTP.

## More features

| Task | Reference |
| --- | --- |
| Virtual LaserWriter, ImageWriter II/LQ (with green-bar paper), DeskWriter, StyleWriter & LPR | [AppleTalk Printing (`aft print`)](Documentation/REFERENCE.md#appletalk-printing-aft-print) |
| Observe or control a Mac’s screen, Screen Curtain & inventory over DDP or UDP 3283 | [Apple Network Assistant (`aft ana`)](Documentation/REFERENCE.md#apple-network-assistant-aft-ana) |
| Send remote Apple Events and inspect live scripting dictionaries (ADSP & `eppc://`) | [Program Linking (`aft ppc`)](Documentation/REFERENCE.md#program-linking--remote-apple-events-aft-ppc) |
| Browse modern HTTPS sites in IE 4/5 or bridge IRC/mail TLS | [Retro HTTP Proxy & TLS Bridge (`aft proxy`)](Documentation/REFERENCE.md#retro-http-proxy--tls-bridge-aft-proxy) |
| Give MacTCP / Open Transport Macs IPv4 NAT over AppleTalk | [MacIP Gateway (`aft macip`)](Documentation/REFERENCE.md#macip-gateway-aft-macip) |
| Route EtherTalk, LocalTalk (LToUDP / TashTalk), and GlobalTalk / AURP zones | [AppleTalk Router (`aft router`)](Documentation/REFERENCE.md#built-in-appletalk-router-aft-router) |
| Connect AfterTalk hosts over the Internet without port forwarding | [Serverless P2P Trusted Peers (`aft p2p`)](Documentation/REFERENCE.md#serverless-p2p-trusted-peers-aft-p2p) |
| Answer Apple Remote Access 1.0/2.0 calls over serial, modem, or TCP | [ARAP Dial-In (`aft talk arap`)](Documentation/REFERENCE.md#appletalk-operations-aft-talk) |
| Diskless-boot New World PowerPC Macs via ProxyDHCP BSDP + TFTP + AFP | [Classic Mac NetBoot (`aft netboot`)](Documentation/REFERENCE.md#classic-mac-netboot-server-aft-netboot) |
| Set Classic Mac clocks over AppleTalk TimeLord or local SNTP | [Network Time Server (`aft time`)](Documentation/REFERENCE.md#network-time-server-aft-time) |
| Inspect, encode, or extract `.bin`, `.hqx`, `.sit`, HFS disk images, resources & icons | [Classic Mac Archives & Resources (`aft mac`)](Documentation/REFERENCE.md#classic-mac-archives-disk-images--resources-aft-mac) |
| Embed an AppleTalk/AFP station in WebAssembly (WASI) or a browser P2P client | [WebAssembly Embed (`Embed/README.md`)](Embed/README.md) |

## Development

- [`Apps/`](Apps/) — `aft` CLI (`AfterTalkCLI`), Platinum GUI (`AfterTalkGUI`), FSKit extension (`AfterTalkFS`), and XPC helper (`AfterTalkHelper`).
- [`Libraries/`](Libraries/) — shared protocol, transport, server, archive, and MCP libraries.
- [`Embed/`](Embed/) — WASI station reactor (`AfterTalkEmbed.wasm`) and static browser P2P client.
- [`Documentation/`](Documentation/) — protocol specs, reverse-engineering notes, and the [full technical reference](Documentation/REFERENCE.md).

Run `swift test` for the Swift test suite. For Classic Mac VM verification, see [VM Lab Setup](Documentation/Testing/VM_LAB_SETUP.md), the [Test Matrix](docs/test-matrix/), and [`AGENTS.md`](AGENTS.md).

## Privacy & telemetry

`AfterTalkGUI` sends anonymous launch pings (app version, OS/version, CPU architecture, locally hashed install UUID — zero IPs, usernames, zones, or files) to TelemetryDeck in release builds. Disabled automatically in debug, CI, and screenshot runs, and opt-out anytime in **Settings → Application → General** or via `DO_NOT_TRACK=1` / `AFTERTALK_NO_TELEMETRY=1`. See [Telemetry & Privacy](Documentation/REFERENCE.md#telemetry--privacy).

## License

[MIT License](LICENSE)
