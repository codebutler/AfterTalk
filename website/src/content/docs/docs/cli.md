---
title: CLI reference
description: Complete reference for the aft CLI — AppleTalk diagnostics, AFP client and server, printing, remote control, Program Linking, Retro Proxy, MacIP, routing, Peer Sharing, Time, NetBoot, Classic Mac archives, and MCP.
---

`aft` is AfterTalk’s command-line tool for scripting, diagnostics, and running headless services on macOS, Linux, and Raspberry Pi without a desktop environment.

## Install and verify

- **macOS:** Open **File → Setup Assistant…** in AfterTalk and click **Install Command…** under **System Integration** to create a `/usr/local/bin/aft` symlink on your `PATH`, or run `/Applications/AfterTalk.app/Contents/MacOS/aft` directly.
- **Linux & Raspberry Pi:** Both `aftertalk` (desktop + CLI) and `aftertalk-cli` (headless CLI only) include `aft`. See [Installation](/AfterTalk/docs/install/).

Verify your installation and view subcommand help anytime:

```bash
aft --help
aft afp connect --help
```

## Global options & environment variables

Every `aft` command accepts these global options:

| Option | Default | Description |
| --- | --- | --- |
| `-l, --log-level <level>` | `none` | Diagnostic log level written to `stderr`: `none`, `trace`, `debug`, `info`, `notice`, `warning`, `error`, `critical`. |
| `-m, --mode <mode>` | `standalone` | Network runtime mode: `standalone` (direct socket/BPF access) or `xpc` (via macOS AfterTalk Helper). |
| `--recv-interface <iface>` | — | Optional separate capture interface in standalone mode (for example `pktap`). |

Passwords are never command-line options, because every user of the computer can read those in process listings. `aft` also refuses URLs that contain one. Use `--password-stdin`, the prompt, or these environment variables:

| Environment variable | Used by |
| --- | --- |
| `AFTERTALK_PASSWORD` | `aft afp connect`, `aft afp unpack`, `aft afp backup`, `aft afp mount`, `aft afp passwd` (current password), `aft ana`, `aft timbuktu`, `aft ppc` |
| `AFTERTALK_VOLUME_PASSWORD` | `aft afp connect`, `aft afp mount`, `aft afp unpack`, `aft afp backup` (password-protected AFP volumes) |
| `AFTERTALK_NEW_PASSWORD` | `aft afp passwd` (new password) |
| `AFTERTALK_SERVER_PASSWORD` | `aft afp serve --auth-user` |
| `AFTERTALK_ARAP_PASSWORD` | `aft talk arap` and `aft talk dialin` |
| `AFTERTALK_PROXY_PASSWORD` | `aft afp serve --proxy-volume` (first volume; `AFTERTALK_PROXY_PASSWORD_2` for the second, and so on) |
| `AFTERTALK_PROXY_VOLUME_PASSWORD` | Volume password for `--proxy-volume`, numbered the same way |
| `AFTERTALK_TURN_PASSWORD` | `aft p2p run --turn-server` |
| `AFTERTALK_P2P_PASSPHRASE` | `aft p2p export` and `aft p2p import` |

## Common AppleTalk transport options

Most AppleTalk commands (`talk`, `afp`, `print`, `ppc`, `ana`, `timbuktu`) share the same transport flags:

| Flag | Description |
| --- | --- |
| `-i, --interface <iface>` | Wired Ethernet interface (such as `en0`, `eth0`, `vmenet0`). Without it, EtherTalk uses the default Ethernet interface. |
| `--ltoudp` | Use zero-privilege LocalTalk over UDP multicast (`239.192.76.84:1954`). |
| `--ltoudp-group <group[:port]>` | Custom LocalTalk over UDP multicast group and port. Selects LocalTalk over UDP without `--ltoudp`. |
| `--serial-device <path\|auto>` | TashTalk USB LocalTalk serial device (for example `/dev/cu.usbserial-...`, `/dev/ttyUSB0`, or `auto` for the only one). |
| `--aurp <host[:port]>` | Tunnel AppleTalk over AURP (RFC 1504, default UDP port `387`). |
| `--aurp-local-port <port>` | Local UDP port for AURP (default `387`). |
| `--transport <kind>` | Explicitly pick a transport (`ethertalk`, `ltoudp`, `tashtalk`, `aurp`, or `tcp` / `udp` where supported). |

Without any of these flags, `aft afp serve`, `aft print serve`, `aft print airprint`, `aft netboot serve --apple2`, `aft time serve`, `aft macip start` and `aft chat serve` run on **every network at once**: each Ethernet network and LocalTalk over UDP. They follow networks that come and go while they run. TashTalk adapters and AURP tunnels are used only when you name them.

---

## `aft talk` — AppleTalk diagnostics & dial-in

Discover zones and services, resolve addresses, send AEP echo pings, inspect live frames, or answer serial/modem dial-in calls.

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft talk discover` | Discover NBP entities (`AFPServer` by default), LAN game lobbies, SLP, or Bonjour servers | `--zone <zone>`, `--name <pattern>`, `--type <type>`, `--all`, `--games`, `--ping`, `--slp`, `--include-slp`, `--slp-scope <scope>`, `--bonjour`, `--include-bonjour`, `--timeout <sec>`, `--watch` |
| `aft talk zones` | Query AppleTalk routers and list zones via RTMP/ZIP | `--local-only`, `--timeout <sec>` |
| `aft talk resolve <target>` | Resolve an NBP name or `net.node` address to its MAC address via AARP. Exits with 1 when nothing answers | `--local-node <1-254>` |
| `aft talk ping <target>` | Send AppleTalk Echo Protocol (AEP) echo requests | `-c, --count <n>` (`0` = unlimited), `--interval <sec>`, `-s, --size <0-585>`, `-t, --timeout <sec>`, `--local-node <1-254>` |
| `aft talk info <target>` | Multi-protocol Remote Computer / Printer Get Info probe. A plain name such as `Mac9` is looked up on AppleTalk; use a full host name, an IP address or `--tcp` for TCP/IP (NBP, AARP/OUI, AEP, AFP, ANA, Timbuktu, PPC, PAP, optional Finder AE) | `--zone <zone>`, `--tcp`, `--port <port>`, `--ping-count <n>`, `--timeout <sec>`, `--deep`, `-u, --user <name>`, `--password-stdin`, `--json` |
| `aft talk sniff` | Live AppleTalk packet dissector (EtherTalk requires standalone BPF access, not `--mode xpc`) | `--filter <aarp,rtmp,zip,nbp,atp,asp,pap,aep,adsp,ddp>`, `-c, --count <n>`, `--hex` |
| `aft talk dialin` *(alias: `arap`)* | Run unified ARAP 1.0/2.0 & PPP dial-in server over serial or TCP | `--protocol <auto\|arap\|ppp>`, `--ppp`, `--serial <dev>`, `--list-serial-ports`, `--baud <rate>`, `--no-flow-control`, `--tcp-port <port>`, `--tcp-host <ip>`, `--modem-answer`, `--modem-init <AT>`, `--guest`, `--user <name>`, `--password-stdin`, `--zone <zone>`, `--network <net>`, `--server-name <name>`, `--max-connect-time <sec>`, `--ppp-subnet <cidr>`, `--ppp-gateway <ip>`, `--ppp-pool-start <ip>`, `--ppp-pool-end <ip>`, `--ppp-dns <ip>`, `--ppp-secondary-dns <ip\|none>`, `--ppp-auth <auto\|pap\|chap\|none>`, `--ppp-mru <bytes>`, `--no-icmp-proxy`, `--host-port <port>` (repeatable), `--bridge-port <spec>` |

```bash
# Discover every AppleTalk entity across all zones on en0
aft talk discover --interface en0 --all

# List active LAN game lobbies with live AEP RTT/jitter and lockstep stall checks
aft talk discover --interface en0 --games --ping

# Discover AFP-over-TCP servers via SLP (Mac OS 8.5–9) or Bonjour (Mac OS X)
aft talk discover --slp
aft talk discover --bonjour

# Ping a Mac over EtherTalk, inspect all its protocols, and sniff NBP/ASP traffic
aft talk ping --interface en0 "Power Mac G4" --count 4 --size 32
aft talk info --interface en0 "Power Mac G4" --json
aft talk sniff --interface en0 --filter nbp,asp,zip --hex

# List serial adapters, then start an Auto ARAP/PPP dial-in server on TCP 2323
aft talk dialin --list-serial-ports
aft talk dialin --tcp-port 2323 --user alex --password-stdin \
  --bridge-port en0:100-105:Studio
```

---

## `aft afp` — File sharing client, server & mounts

Connect to classic AFP 1.1–3.2 servers, share local folders, change AFP user passwords, or mount AFP volumes via FUSE 3 on Linux.

### `aft afp connect`

Open an interactive AFP prompt or execute a single command and exit.

- **Connection:** `-H, --host <host|net.node.socket>` (required), `-p, --port <548>`, `--transport`, `-i, --interface`, `--ltoudp`, `--ltoudp-group <group[:port]>`, `--ltoudp-port <1954>`, `--serial-device`, `--aurp`, `--aurp-local-port`, `--local-node`
- **Authentication:** `-u, --user <name>`, `--password-stdin` (or `AFTERTALK_PASSWORD`), `-g, --guest`, `--uam <guest|cleartext|randnum|2way|dhcast128|dhx2>`. If a server accepts passwords only unencrypted, `aft` does not send yours unless you pass `--uam cleartext`. Over TCP/IP, without a password from you, `aft` uses the one that the desktop app saved for the same host, port, and user name, and asks only if there is none. macOS may ask you to allow access to the Keychain.
- **Volume & execution:** `-v, --volume <name>`, `--list-volumes`, `-c, --command <cmd>`, `--read-only`

```bash
# Interactive session over TCP/IP
aft afp connect --host 192.168.1.25 --user pat --password-stdin

# Non-interactive listing over EtherTalk
aft afp connect --transport ethertalk --interface en0 --host 100.42.250 \
  --guest --volume "Macintosh HD" --command "ls -la"

# List volumes on a server and exit
aft afp connect --host 192.168.1.25 --guest --list-volumes
```

Commands can also come from a file or pipe, one per line. The first one that fails ends the script with exit code 1, so `printf 'get Notes\nrm Notes\n' | aft afp connect …` never deletes a file that it could not download.

#### Interactive REPL commands

Inside `aft afp connect` (or passed to `--command`), the following commands are available:

| Command | Usage | Description |
| --- | --- | --- |
| `ls` | `ls [-a] [-l] [-U] [path]` | List files (`-a` invisible, `-l` Type/Creator/size/date, `-U` creation time) |
| `cd` | `cd <path>` | Change working directory |
| `get` | `get [--zip] <remote> [local]` | Download a file or directory preserving forks and FinderInfo (`--zip` exports a lossless `__MACOSX` AppleDouble `.zip`) |
| `put` | `put [--unzip] <local> [remote]` | Upload a file preserving forks and FinderInfo (`--unzip` unpacks a lossless Mac `.zip` directly onto the volume) |
| `cat` | `cat <path>` | Display text file contents |
| `stat` | `stat <path>` | Show forks, Type/Creator, Finder flags, and timestamps |
| `size` | `size [path]` | Calculate total file or directory size |
| `df` | `df` | Show volume capacity and free space |
| `mkdir` | `mkdir <name>` | Create a folder |
| `mv` | `mv <old> <new>` | Rename a file or folder |
| `rm` | `rm <path>` | Delete a file |
| `resdump` | `resdump <path> [type] [id]` | Inspect resource fork entries and payloads |
| `settype` | `settype <path> <type> <creator>` | Set 4-character HFS Type and Creator codes |
| `detecttype` | `detecttype [-a] <remote>` | Guess Type/Creator from content (`-a` applies it) |
| `ldetecttype` | `ldetecttype [-a] <local>` | Guess Type/Creator for a local file (`-a` writes xattr) |
| `dtdb` | `dtdb <creator> [type]` | Query the volume’s Desktop Database for app/icon records |
| `passwd` | `passwd [-u user] [--uam ...]` | Change AFP account password via `FPChangePassword` |
| `help` / `quit` / `exit` | `help [cmd]` | Show command help or disconnect |

In a path, `/` separates folders. For a `/` that is part of a Mac name, type `:`, which no Mac name contains: `get "Reports/May 1:2"` downloads the file `May 1/2` in the folder `Reports`. Files are saved under the same spelling on your computer.

### `aft afp serve`

Run a headless AppleShare / AFP 1.1–3.2 server over EtherTalk, LToUDP, TashTalk, and/or TCP/IP (with Bonjour, SLP, server-side `FPCatSearch`, live read-only disk image volumes, and optional Time Machine `_adisk._tcp` advertisement).

- **Volumes (at least one `--volume`, `--image`, or `--proxy-volume` required):**
  - `-v, --volume <local_path:VolumeName>` (repeatable) — share a local directory
  - `--image <path[:VolumeName]>` (repeatable) — serve a classic Mac disk image (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, Disk Copy 4.2 / NDIF) as a live read-only AFP volume
  - `--proxy-volume <afp://[user@]host[:port]/VolumeName[?name=DisplayName&ro=1]>` (repeatable) — bridge a remote AFP-over-TCP server (Mac OS X 10.6+, Netatalk, NAS) to Classic Macs with zero host mounting
- **Identity & network:** `--name <computer name>`, `--transport <ethertalk|ltoudp|tashtalk|aurp|tcp>`, `-i, --interface`, `--ltoudp`, `--ltoudp-group <group[:port]>`, `--serial-device`, `--aurp` (each picks one network; without them the server is on every AppleTalk network), `--tcp`, `--tcp-only`, `--tcp-host <0.0.0.0>`, `--tcp-port <548>`, `--no-bonjour`, `--no-slp`
- **Time Machine & quotas:** `--time-machine` (advertise writable `--volume` shares as native Time Machine `_adisk._tcp` targets via Bonjour; enables TCP/DSI automatically and cannot be combined with `--read-only`), `--quota-mb <MB>` (optional per-volume maximum capacity reported in `FPGetVolParms` and enforced on writes)
- **Access & policies:** `--read-only`, `--auth-user <user>` (password in `AFTERTALK_SERVER_PASSWORD`), `--no-guest`, `--guest-write` (guests may otherwise only read), `--login-message <text>`
- **Real-hardware quirk guards:** `--legacy-volume-cap <none|2gb|4gb>`, `--uam-policy <uniform|all|strict-tcp|modern-tcp>` (`uniform`, the default, leaves Cleartext out on TCP/IP), `--appletalk-uams <list>`, `--tcp-uams <list>`, `--mac-encoding <macroman|shift-jis>`, `--unicode-normalization <nfc|nfd|preserve>`, `--fix-a-fork`

```bash
AFTERTALK_SERVER_PASSWORD="secret" AFTERTALK_PROXY_PASSWORD="secret2" aft afp serve \
  --tcp --name "Archive Server" \
  --auth-user alex --no-guest \
  --volume "$HOME/VintageApps:Vintage Apps" \
  --image "$HOME/Images/MacOS922.iso:Mac OS 9.2.2 Install" \
  --proxy-volume "afp://alex@192.168.1.50/Macintosh%20HD?name=Snow+Leopard+HD&ro=1"
```

### `aft afp unpack`

Recursively peel nested Classic Mac archives (`.hqx` → `.bin` → `.sit` → `.zip` → `.dsk`/`.img`/`.smi`) on the host CPU and inspect them locally, extract them to a local directory, or upload the ready-to-run Classic Mac files and folders straight onto a remote AFP volume preserving both forks, 32-byte FinderInfo, lock flags, and timestamps.

- **Arguments:** `<archive>` (local path, required), `[<remote-dir>]` (AFP destination directory; omit with `--dry-run` or `--output-dir`)
- **Local modes:** `--dry-run`, `-o, --output-dir <dir>`
- **Unpacker guards & options:** `--max-depth <4>`, `--max-size-mb <256>` (in total; without it, one file can have 128 MiB), `--max-files <4096>`, `--no-disk-images`, `--no-zip`, `--strict-depth`, `--no-wrap`
- **AFP connection & auth:** Same host, transport, authentication, and volume flags as [`aft afp connect`](#aft-afp-connect) (`-H/--host`, `-p/--port`, `--transport`, `-i/--interface`, `--ltoudp`, `--serial-device`, `--aurp`, `-u/--user`, `--password-stdin`, `-g/--guest`, `--uam`, `-v/--volume`)

```bash
# Inspect all nested layers and file tree locally without connecting or writing
aft afp unpack ~/Downloads/Marathon.img.sit.hqx --dry-run

# Extract all nested layers to a local folder preserving forks & FinderInfo
aft afp unpack ~/Downloads/Marathon.img.sit.hqx --output-dir ./Marathon

# Unpack locally and upload directly onto a vintage Mac AFP volume
AFTERTALK_PASSWORD="secret" aft afp unpack ~/Downloads/Marathon.img.sit.hqx "/Games" \
  --host 192.168.1.50 --user alex --volume "Macintosh HD"
```

### `aft afp passwd` & `aft afp mount`

- **`aft afp passwd`** changes an account password on a remote AFP server (`-H/--host`, `-u/--user`, current password in `AFTERTALK_PASSWORD`, new one in `AFTERTALK_NEW_PASSWORD`, or both at the prompt, `--uam <cleartext|randnum|2way|dhcast128>`, `--allow-cleartext-password` for a server that accepts passwords only unencrypted, plus transport flags).
- **`aft afp mount <mount-point>`** mounts a remote AFP volume via **FUSE 3** on Linux (accepts the same host/auth/transport/volume flags as `connect` except `--uam`, plus `--allow-cleartext-password`, `--read-only` and `--allow-other`, which lets other local users read the volume but not write to it). On macOS 26+, use `mount -F -t aft` as shown in [Mounting shared disks](/AfterTalk/docs/file-sharing/#mounting-shared-disks).

```bash
mkdir -p "$HOME/MacShare"
aft afp mount "$HOME/MacShare" --host 192.168.1.50 \
  --user alex --password-stdin --volume "Macintosh HD"
```

### `aft afp backup`

Run one-shot or continuously scheduled incremental AFP pull-backups from a vintage Mac into timestamped local snapshot directories (`<dest>/<YYYY-MM-DD_HHMMSS>/<VolumeName>/` plus `manifest.json`). Preserves data forks, resource forks, 32-byte FinderInfo, Type/Creator codes, and creation/modification dates while hard-linking unchanged files from the previous snapshot.

- **Required:** `-d, --dest <dir>` (plus `-H, --host <host|net.node.socket>` unless `--list-snapshots` is set)
- **Connection & auth:** same transport/auth flags as `aft afp connect` (`-p/--port`, `--transport`, `-i/--interface`, `--ltoudp`, `--ltoudp-group`, `--ltoudp-port`, `--serial-device`, `--aurp`, `--aurp-local-port`, `--local-node`, `-u/--user`, `--password-stdin`, `-g/--guest`, `--uam`, `-v/--volume`, `--path <subpath>`)
- **Backup & scheduling:** `--dry-run`, `--list-snapshots`, `--schedule <hourly|daily|weekly>`, `--keep <n>`, `--overdue-hours <hours>`, `--include-system-folders`, `--name <label>`, `--json`
- **Exit code:** 0 for a complete backup, 2 if some files could not be copied, and 1 if the backup failed or was stopped

```bash
# One-shot incremental backup over TCP/IP (for cron)
aft afp backup --host 192.168.1.54 --user alex --password-stdin \
  --volume "Macintosh HD" --dest "$HOME/Vintage Backups/G4" --keep 14

# Dry-run incremental diff over EtherTalk without touching disk
aft afp backup --transport ethertalk --interface en0 --host 65280.88.250 \
  --guest --volume "Macintosh HD" --dest "$HOME/Vintage Backups/Quadra800" --dry-run

# Continuous daily backup daemon on a headless Raspberry Pi
AFTERTALK_PASSWORD="secret" aft afp backup --host 192.168.1.54 --user alex \
  --volume "Macintosh HD" --dest /srv/backups/g4 --schedule daily --keep 30

# List snapshots and check overdue health
aft afp backup --dest /srv/backups/g4 --list-snapshots --overdue-hours 36 --json
```

---

## `aft print` — AppleTalk PAP, LPR & AirPrint

Discover classic AppleTalk printers, send files to vintage printers, host virtual PostScript, ImageWriter, DeskWriter, StyleWriter, and LPR printers, or bridge physical AppleTalk printers onto AirPrint / IPP 2.0.

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft print list` *(alias: `discover`)* | Discover AppleTalk printers via NBP and query live PAP status | `--zone <zone>`, `--timeout <sec>`, `--type <laserwriter\|imagewriter\|lq\|deskwriter\|epson\|sc880\|bjc4550\|csw4500\|csw6500\|stylewriter\|lw300>` |
| `aft print status <printer>` | Query PAP status string from a printer | `--type <kind>`, `--zone <zone>` |
| `aft print send <file>` | Send `.txt`, an image, or a raw stream to a printer, or `.ps` and `.pdf` to a LaserWriter | `-p, --printer <name\|addr>` (required), `--type <kind>`, `--color`, `--zone <zone>` |
| `aft print serve` | Host virtual AppleTalk printers and/or RFC 1179 LPR spooler | `--name <name>`, `--type <laserwriter\|imagewriter\|lq\|deskwriter\|stylewriter\|all>`, `--green-bar`, `--output-dir <dir>`, `--output-format <pdf\|png\|raw>`, `--cups-printer <queue>`, `--pdf` / `--no-pdf`, `--zone <zone>`, `--max-jobs <n>`, `--lpr`, `--lpr-only`, `--lpr-host <ip>`, `--lpr-port <515>` |
| `aft print airprint` *(default: `start`)* | Bridge AppleTalk printers to AirPrint / IPP 2.0 & IPP Everywhere over HTTP & Bonjour (`_ipp._tcp`) | `--bind <0.0.0.0>`, `--port <8631>`, `-p, --printer <name\|object:Type\|net.node.socket>` (repeatable; skips auto-discovery unless `--all` is passed), `--all`, `--type <laserwriter\|imagewriter\|lq\|deskwriter\|stylewriter\|epson\|sc880\|bjc4550\|csw4500\|csw6500\|lw300>` (repeatable), `--name <name>`, `--color` / `--no-color`, `--bonjour` / `--no-bonjour`, `--zone <*>`, `--timeout <3.0>` |
| `aft print airprint list` | Discover AppleTalk printers and preview their AirPrint URIs and Bonjour TXT keys | `--zone <*>`, `--timeout <3.0>`, `--type <laserwriter\|imagewriter\|lq\|deskwriter\|stylewriter\|epson\|sc880\|bjc4550\|csw4500\|csw6500\|lw300>`, `--port <8631>` |
| `aft print cups` | List local CUPS printer queues available for `--cups-printer` | *(global options only)* |
| `aft print utility info [<target>]` | Query PostScript LaserWriter diagnostics (product, PS version, page count, VM, startup page, PAP status) | `-p/--printer <name\|addr>`, `--zone <zone>`, `--password <0>`, `--json` |
| `aft print utility fonts [<target>]` | List installed ROM, RAM, and disk PostScript fonts on a LaserWriter | `-p/--printer <name\|addr>`, `--zone <zone>`, `--password <0>`, `--json` |
| `aft print utility startup-page [<target>]` | Query or toggle a LaserWriter’s power-on startup page | `-p/--printer <name\|addr>`, `--zone <zone>`, `--password <0>`, `--enable`, `--disable` |
| `aft print utility rename <new-name>` | Rename an AppleTalk PostScript printer (1–31 MacRoman bytes) | `-p/--printer <name\|addr>` (required), `--zone <zone>`, `--password <0>` |
| `aft print utility download-font <path>` | Download a Type 1 (`.pfa`/`.pfb`) or Classic Mac `LWFN` font to printer RAM or disk | `-p/--printer <name\|addr>` (required), `--destination <ram\|disk>`, `--zone <zone>`, `--password <0>` |
| `aft print utility exec [<postscript>]` | Execute a PostScript snippet over PAP, or omit both snippet and `--file` for an interactive `PS>` REPL | `-p/--printer <name\|addr>` (required), `--file <path>`, `--zone <zone>`, `--password <0>` |

```bash
# Host all classic virtual printers plus LPR, saving printouts as PDFs
aft print serve --type all --lpr --green-bar \
  --output-format pdf --output-dir "$HOME/Prints"

# Send a PDF to a physical LaserWriter on your AppleTalk network
aft print send document.pdf --interface en0 --printer "LaserWriter 16/600"
# Query diagnostics, list fonts, or run PostScript on a LaserWriter over PAP
aft print utility info --interface en0 "LaserWriter 16/600 PS" --json
aft print utility download-font --interface en0 -p "LaserWriter 16/600 PS" ./Font.pfb --destination ram
aft print utility exec --interface en0 -p "LaserWriter 16/600 PS" "statusdict begin pagecount == end"

# Bridge all discovered AppleTalk printers onto AirPrint / IPP 2.0 & IPP Everywhere (port 8631)
aft print airprint

# Bridge a specific Color ImageWriter II without auto-discovery
aft print airprint \
  --printer "Color ImageWriter II:ImageWriter" --type imagewriter --color
```

---

## `aft ana` & `aft timbuktu` — Remote control & administration

Remote screen observation, keyboard/mouse control, screen projection, file push, chat, audio intercom, and power management are provided through two commands matching the classic Mac protocols.

### `aft ana` — Apple Network Assistant 3.6–4.0 & ARD 1.0–1.2

Shared transport flags: `--transport <ethertalk|udp>`, `-i/--interface`, `--ltoudp`, `--serial-device`, `--aurp`, `--zone`, `--port <3283>`, `--timeout <3.0>`.
Shared auth flags: `-u/--user` (OS X ARD 1.x), `--password-stdin` (or `AFTERTALK_PASSWORD`), `--admin-name`. Leave out `--user` for classic Macs, which have no user names. Over UDP, `aft` never falls back to the weak classic sign-in when a user name is given.

| Category | Subcommands | Notable flags |
| --- | --- | --- |
| **Discovery & status** | `list`, `status <host>`, `privileges <host>`, `info <host>`, `ping <host>` | `list`: `--all-zones`, `--target <broadcast-ip>` |
| **Screen observe & control** | `observe <host>`, `input <host>`, `share-screen [host]` | `observe`: `--out <png>`, `--duration <sec>`, `--control`, `--legacy`, `--click <x,y>`; `input`: `--action <move\|click\|double-click\|drag\|key\|type>`, `--x`, `--y`, `--to-x`, `--to-y`, `--key`, `--text`, `--modifiers`; `share-screen`: `--list-sources`, `--image <path>`, `--display <id>`, `--window <id\|title>`, `--fps`, `--duration`, `--encoding <auto\|tile\|8bit\|16bit\|32bit>`, `--no-scale` |
| **Messages, chat & audio** | `message <host> <text>`, `chat <host>`, `announce <host>`, `talk <host>` | `message`: `--admin-name`; `chat`: `--message`, `--wait-reply`, `--duration`, `--show-typing`; `announce`: `--file <wav>`, `--tone <hz>`, `--chime`, `--mic`, `--codec <pcm\|mace3\|mace6>`, `--sample-rate`, `--duration`, `--volume`; `talk`: `--duration`, `--codec`, `--sample-rate`, `--file`, `--record-out <wav>`, `--no-speaker` |
| **Files & apps** | `copy <host> <paths...>`, `launch <host> <app>`, `quit <host>`, `rename <host> <new-name>`, `empty-trash <host>` | `copy`: `-d/--dest <desktop\|top\|system\|extensions\|control-panels\|preferences\|apple-menu\|documents\|fonts\|startup\|shutdown\|HFS:Path>`, `--conflict <cancel\|replace>`, `--replace`, `--open`, `--raw-archive`, `--type`, `--creator`, `--name`, `--checksum`; `quit`: `--all` |
| **Screen curtain & power** | `lock <host>`, `unlock <host>`, `logout <host>`, `restart <host>`, `shutdown <host>`, `sleep <host>`, `wake <host>`, `wol <mac>` | `lock`: `--message`; `restart`/`shutdown`: `--force`; `wol`: `--broadcast`, `--port <3283>` |

```bash
# Discover ANA/ARD workstations over EtherTalk or UDP, then capture a screenshot
aft ana list --interface en0 --all-zones
aft ana observe --transport udp 192.168.1.50 --password-stdin --out mac9.png

# Push a file to the remote Mac's Desktop and open it
aft ana copy --interface en0 "Power Mac G4" ./ReadMe.txt --dest desktop --open
```

### `aft timbuktu` — Farallon / Netopia Timbuktu Pro 3–5

Shared transport flags: `--transport <ethertalk|tcp>`, `-i/--interface`, `--ltoudp`, `--serial-device`, `--aurp`, `--zone`, `--port <407>`, `--timeout <5.0>`.
Shared auth flags: `-u/--user`, `--password-stdin` (or `AFTERTALK_PASSWORD`), `--old-guest`, `--client-name`, `--allow-cleartext-password` (needed for Timbuktu Pro 1.x–2.x hosts, which accept passwords only in a form others on the network can read).

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft timbuktu list` | Discover Timbuktu hosts via NBP | *(transport options)* |
| `aft timbuktu info <host>` | Inspect identity, auth method, and capabilities | `--service <control\|observe\|send\|exchange>` |
| `aft timbuktu observe <host>` | Capture live remote screen to PNG | `-o, --out <png>` (required), `--settle-ms <600>` |
| `aft timbuktu input <host>` | Send remote mouse/keyboard events and Classic Mac special key combos | `--click <x,y>`, `--double-click <x,y>`, `--move <x,y>`, `--key <name\|combo>` (`cmd+shift+3`, `cmd+opt+esc`, `cmd+power`, `cmd+tab`, `f1`–`f15`, `help`, `clear`, `del`, `return`, …), `--modifiers <command,shift,option,control,capslock>`, `--type <text>`, `--press-return`, `--before-out <png>`, `--after-out <png>`, `--wait-ms <600>` |
| `aft timbuktu flashnote <host> <message>` | Send a FlashNote message with optional file attachments | `--attach <path>` (repeatable) |
| `aft timbuktu clipboard get <host>` | Pull text or `PICT` image from a Timbuktu Pro host’s clipboard (Service 4) | `-o, --out <path>` |
| `aft timbuktu clipboard set <host> [<text>]` | Push UTF-8 text or a PNG/PICT image to a Timbuktu Pro host’s clipboard | `-f, --file <path>`, `--stdin` |

---

## `aft ppc` — Program Linking & AppleScript

Send Apple Events, inspect `aete` scripting dictionaries, and run AppleScript against classic Macs over AppleTalk ADSP or Mac OS 9 TCP/IP (`eppc://`, port `3031`).

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft ppc hosts` | Discover `PPCToolBox` hosts via NBP | *(transport options + `--zone`, `--timeout`)* |
| `aft ppc list <host>` | List linkable running applications (`IPCListPorts`) | *(accepts NBP name, `net.node.socket`, or `eppc://host[:port]`)* |
| `aft ppc dictionary <host> <app>` | Fetch and decode an app’s `aete` scripting dictionary | `-u/--user`, `--password-stdin`, `--language <0>` |
| `aft ppc eval <script>` | Evaluate an AppleScript snippet remotely | `--host <target>`, `--check-only`, `--event-log`, `--pretty` / `--no-pretty`, `-u/--user`, `--password-stdin` |
| `aft ppc run <file-path>` | Run a `.applescript` file (or `-` for stdin) | `--host <target>`, `--check-only`, `--event-log`, `--pretty` / `--no-pretty`, `-u/--user`, `--password-stdin` |
| `aft ppc action <host> <action>` | Run built-in action: `restart`, `shutdown`, `sleep`, `empty-trash`, `quit`, `open` | `--app <name>`, `-u/--user`, `--password-stdin` |
| `aft ppc send <host> <app> <class> <id>` | Send a raw 4CC Apple Event | `--direct-text`, `--direct-int`, `--direct-type`, `--no-reply`, `-u/--user`, `--password-stdin` |
| `aft ppc clipboard get <host>` | Pull text or `PICT` image from a Classic Mac’s clipboard (`'Jons'/'gClp'`) | `--app <Finder>`, `--type <auto\|text\|pict>`, `-o, --out <path>`, `--info`, `-u/--user`, `--password-stdin` |
| `aft ppc clipboard set <host> [<text>]` | Push UTF-8 text or a PNG/PICT image to a Classic Mac’s clipboard (`'Jons'/'pClp'`) | `--app <Finder>`, `-f, --file <path>`, `--stdin`, `--type <auto\|text\|pict>`, `-u/--user`, `--password-stdin` |

```bash
aft ppc eval --host eppc://192.168.1.50 --user alex --password-stdin \
  'tell application "Finder" to get name of every disk'
aft ppc clipboard get --interface en0 "Power Mac G4" --user alex --password-stdin
```

---

## `aft proxy` — Retro HTTP Proxy & TLS Bridge

Run the Retro HTTP Proxy (default port `1984`), the Retro TLS Bridge (`stunnel`-style plaintext-to-TLS/STARTTLS forwarder), or both together.

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft proxy http` | Run the Retro HTTP Proxy standalone | `--host <0.0.0.0>`, `-p/--port <1984>`, `--transform <passthrough\|retro\|wayback>`, `--wayback-date <YYYYMMDD>`, `--wayback-base-url <url>`, `--no-https-upgrade`, `--no-image-transcode`, `--max-image-width <640>`, `--max-body-bytes <n>`, `--connect-timeout <sec>`, `--allow-insecure-tls` |
| `aft proxy tls` | Run the Retro TLS Bridge standalone | `--list-presets`, `--tls-bind-host <0.0.0.0>`, `--preset <irc\|imaps\|pop3s\|smtps\|smtp-starttls\|nntps>` (repeatable), `-f/--forward <localPort:host:port[:none\|smtp\|imap\|pop3]>` (repeatable), `--allow-insecure-tls` |
| `aft proxy serve` | Run both HTTP Proxy and TLS Bridge together | *(combines all `http` and `tls` options)* |

```bash
aft proxy serve --port 1984 --transform retro \
  --preset irc --preset imaps \
  --forward 1587:smtp.example.com:587:smtp
```

---

## `aft macip` — MacIP Gateway

Give LocalTalk or AppleTalk-only Macs IPv4 internet access using zero-root userspace NAT, or connect them directly to your network.

- **`aft macip start`**: `-i/--interface <iface|ltoudp|tashtalk:///dev/...>`, `--subnet <192.168.199.0/24>`, `--gateway-ip <ip>`, `--pool-start <ip>`, `--pool-end <ip>`, `--dns <ip>` (default: this computer's DNS server, also after it changes), `--secondary-dns <ip>`, `--name <computer name>`, `--zone <*>`, `--socket <72>`, `--mtu <576>`, `--lease-duration <3600>`, `--no-icmp-proxy`, `--host-port <port>` (repeatable, 1-65535; lets clients reach a service on a non-standard port of this computer).
- **Directly on your network**: `--direct` gives Macs addresses from your network's DHCP server, or from `--pool-start` to `--pool-end`. It needs root, or `--mode xpc` on macOS, and can't be combined with `--subnet` or `--gateway-ip`. `--lan-interface <iface>` picks the Ethernet or Wi-Fi interface (default: the one this computer uses for the internet). See [Connect directly to your network](/AfterTalk/docs/dial-in/#connect-directly-to-your-network).

```bash
aft macip start --subnet 192.168.199.0/24 --dns 1.1.1.1
sudo aft macip start --direct
```

---

## `aft router` — Phase 1/2 AppleTalk Internet Router

Route AppleTalk between Ethernet (Phase 2 and optional Phase 1 transition), zero-root UDP Ethernet (QEMU), TashTalk LocalTalk (Phase 1), LocalTalk over UDP (Phase 1), and AURP tunnels.

- **`aft router start`**:
  - `-p, --port <spec>` (repeatable): `<iface>:<start-end>:<zone[,zone2]>`, `<iface>:softseed:<start-end>:<zone[,zone2]>`, `<iface>:nonseed` (bootstraps via ZIP `GetNetInfo`), `udp://<host>:<port>:<start-end>:<zone>` / `udp-eth://<host>:<port>:<start-end>:<zone>` / `udp-eth@<host>:<port>:<start-end>:<zone>` (zero-root QEMU UDP Ethernet Phase 2 port; also supports `localHost:localPort@remoteHost:remotePort` and `:nonseed` / `:softseed`), `ltoudp:<net>:<zone>`, `ltoudp@<group>:<port>:<net>:<zone>`, or `tashtalk[@<serial-dev>|auto]:<net>:<zone>`
  - `--phase1-transition`: Serve EtherTalk Phase 1 (Ethernet II `0x809B`/`0x80F3`) alongside Phase 2 on Ethernet ports (LocalTalk, TashTalk, and LToUDP ports serve Phase 1 automatically)
  - `--aurp-peer <host[:port]>` (repeatable), `--aurp-local-port <387>`, `--aurp-passive`, `--no-tashtalk-hotplug`, `--status-interval <15>` (`0` = topology changes only)

```bash
aft router start --phase1-transition \
  --port en0:100-105:Studio \
  --port udp-eth://127.0.0.1:15000:110-115:QEMU \
  --port ltoudp:200:Workshop \
  --aurp-peer globaltalk.example.com:387
```

---

## `aft p2p` — Peer Sharing

Manage your encrypted peer identity, invites, trust requests, folder ACLs, and run the headless Peer Sharing daemon.

| Subcommand | Description | Key flags / arguments |
| --- | --- | --- |
| `aft p2p id` | Print your peer code (`aft1…`), its link, and fingerprint | `--seed-hex <64-hex>` (the identity of `p2p run --seed-hex`) |
| `aft p2p invite` | Generate a single-use auto-approve invite link | `--apple-share` / `--no-apple-share`, `--printing`, `--bridge`, `--name <name>`, `--expires-hours <168>` |
| `aft p2p trust <ref>` | Send a signed trust request to a peer code or invite link | `--note <text>`, `--name <name>`, `--zone <zone>` (default: `--name`) |
| `aft p2p approve <peer>` | Approve a pending incoming request | `--printing`, `--bridge` |
| `aft p2p ignore <peer>` / `cancel <peer>` | Dismiss an incoming or cancel an outgoing request | `<peer>` (ID prefix or fingerprint) |
| `aft p2p permissions <peer>` | Update per-peer sharing flags | `--apple-share` / `--no-apple-share`, `--printing` / `--no-printing`, `--bridge` / `--no-bridge` |
| `aft p2p share-acl <peer> <share> <level>` | Override folder access for one peer | `<level>`: `default`, `hidden`, `read_only`, `read_write` |
| `aft p2p revoke <peer>` / `block <peer>` / `unblock <peer>` | Revoke trust or manage blocked peers | `<peer>` |
| `aft p2p directory` | Browse peers advertising on the public directory, including which ones run an incompatible version of AfterTalk | `--wait <4>` |
| `aft p2p status` | Show local identity, trusted peers, pending requests, and blocks | — |
| `aft p2p export` / `import <file>` | Back up or restore your encrypted peer identity | `export`: `--out <file>`; both: `--passphrase-stdin` (or `AFTERTALK_P2P_PASSPHRASE`, or the prompt) |
| `aft p2p run` | Run the headless Peer Sharing daemon (with automatic safe soft-seed local LAN bridging for bridged peers) | `--visibility <unlisted\|discoverable\|public>`, `--name <name>`, `--zone <zone>` (default: `--name`), `--note <text>`, `--relay <wss://...>` (repeatable), `--turn-server <host:port>`, `--turn-username <name>`, `--relay-only`, `--share <path\|Name=path>` (repeatable), `--auto-lan-bridge` / `--no-auto-lan-bridge`, `--interface <en0\|ltoudp\|tashtalk@...>` (repeatable), `--bridge-lan`, `--seed-hex <64-hex>`, `--pow <12>`, `--no-stun`, `--auto-approve-peer <aft1...>` (repeatable), `--auto-approve` (loopback `--relay` only, never with `--bridge-lan`), `--trust <aft1...>` (repeatable), `--join-lobby`, `--lobby` / `--no-lobby`, `--no-lobby-messages-from-anyone`, `--status-json` |

---

## `aft time` — TimeLord & SNTP time server

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft time serve` | Serve TimeLord (AppleTalk ATP) and/or local SNTP/NTP (UDP 123) | `--timelord` / `--no-timelord`, `--sntp` / `--no-sntp`, `--sntp-port <123>`, `--sntp-host <0.0.0.0>`, `--local` (default) or `--gmt`, `-n/--name <name>`, `--zone <*>`, `-i/--interface <iface>`, `--transport <ethertalk\|ltoudp\|aurp>`, `--socket <204>` |
| `aft time query` | Query an SNTP or TimeLord server | `--sntp <host>`, `--port <123>`, `--ntp-version <4>`, `-i/--interface <iface>`, `--server <name\|addr>`, `--zone <*>`, `--gmt`, `--timeout <3.0>` |

```bash
aft time serve --sntp-port 123
aft time query --sntp 127.0.0.1 --port 123
```

---

## `aft chat` — Chat rooms for classic Macs

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft chat serve` | Open a chat room for GlobalTalk Chat and show what people write | `--name <room>`, `--join` (to write in it; `/picture photo.png` sends a picture), `--computer-name <name>`, `--zone <*>`, `-i/--interface <iface>` or `--transport <ethertalk\|ltoudp\|aurp>` (one network only), `--socket <205>` |
| `aft chat rooms` | List the chat rooms on the network | `--zone <*>`, `-i/--interface <iface>`, `--transport` |
| `aft chat join <room>` | Take part in a room, one message per line | `--computer-name <name>`, `--zone <*>`, `-i/--interface <iface>`, `--transport` |
| `aft chat send <room> <message>` | Send one message and leave | the same as `join` |

```bash
aft chat serve --interface en0 --name "Lounge" --join
aft chat join "Lounge" --interface en0
```

See [Chat Rooms](/AfterTalk/docs/chat/) for how to join from a vintage Mac.

---

## `aft netboot` — Classic Mac & Apple II NetBoot server

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft netboot serve` | Run PowerPC BSDP ProxyDHCP + TFTP + AFP-TCP (+ optional NetBoot 1.0 BOOTP) and/or Apple IIgs/IIe `a2boot` ATP + AppleTalk AFP 1.1/2.0 | `--images-dir <dir>`, `--clients-dir <dir>`, `--server-ip <ip>`, `--bind-host <0.0.0.0>`, `--tftp-port <69>`, `--bsdp-port <67>`, `--afp` / `--no-afp`, `--afp-port <548>`, `--name <computer name + NetBoot>`, `--allow-mac <MAC>` (repeatable), `--afp-user <netboot>` and `--afp-password-stdin` (or `AFTERTALK_PASSWORD`), both only with `--no-afp`, `--enable-netboot1`, `--netboot1-range <start-end>`, `--reservation <MAC=IP>` (repeatable), `--netboot1-mask <255.255.255.0>`, `--netboot1-router <ip>`, `--netboot1-dns <ip>`, `--apple2`, `--boot-dir <dir>`, `--interface <iface>`, `--zone <*>`, `--a2-socket <3>`, `--prodos16-boot-blocks <path>`, `--apple2e-boot-blocks <path>`, `--prodos16-image <path>`, `--a2-afp` / `--no-a2-afp`, `--a2-volume-dir <dir>`, `--a2-volume-name <A2BOOT>`, `--a2-guest` / `--no-a2-guest`, `--a2-afp-user <user>`, `--a2-afp-password-stdin` (or `AFTERTALK_APPLE2_PASSWORD`) |
| `aft netboot list` | Scan and list discovered PowerPC `.nbi` boot sets and Apple II `a2boot` files | `--images-dir <dir>` (required) |
| `aft netboot shadows` | Inspect per-client writable PowerPC shadow `.img` files | `--clients-dir <dir>` (required) |

---

## `aft mac` — Classic Mac archives, disk images & resources

Inspect, encode, decode, and extract Classic Mac files locally without a network connection.

| Subcommand | Usage | Description |
| --- | --- | --- |
| `aft mac inspect` | `aft mac inspect <file>` | Identify and summarize `.bin`, `.hqx`, `.sit`, lossless Mac `.zip`, MacPaint (`PNTG`), HyperCard (`STAK`), HFS disk images (`.dsk`/`.img`/`.smi`/DC42/NDIF/APM), AppleDouble (`._*`), resource forks, or local files |
| `aft mac encode` | `aft mac encode <input> -o <out> -f <macbinary\|binhex\|maczip> [--macbinary-version <1\|2\|3>] [--type <4CC>] [--creator <4CC>]` | Encode a local file (with its resource fork and FinderInfo) to MacBinary, BinHex 4.0, or lossless `__MACOSX` Mac `.zip` |
| `aft mac decode` | `aft mac decode <input> [-o <output-dir>] [-r, --recursive] [--max-depth <4>] [--max-size-mb <n>]` | Decode `.bin`, `.hqx`, `.sit`, lossless Mac `.zip` or an HFS disk image preserving forks and FinderInfo. Files that are already in the folder stay as they are, and a new one with the same name gets a number, such as `Read Me 2`. Fails after unpacking what it can if an archive was cut off (pass `-r`/`--recursive` to peel all nested archive & disk-image layers) |
| `aft mac diskimage list` | `aft mac diskimage list <image> [-p <path>]` | List files and folders inside a Classic HFS disk image |
| `aft mac diskimage extract` | `aft mac diskimage extract <image> <innerPath> [-o <output>]` | Extract a file from an HFS disk image preserving forks and FinderInfo. Without `-o`, a file that is already there is kept and the new one gets a number |
| `aft mac resources` | `aft mac resources <file> [-t <4CC>] [--id <int16>] [--disasm] [--hex] [-e <path>]` | List, decode, disassemble, or export resources (`DLOG`/`DITL`, `ALRT`, `WIND`, `MENU`/`MBAR`, `CURS`/`crsr`, `PAT `/`ppat`, `cicn`, `NFNT`/`FONT`, `clut`/`pltt`, `vers`, `STR `/`STR#`, `BNDL`/`FREF`, `SIZE`, `cfrg`, `CODE`/`DRVR`, `PICT`, `snd `, `styl`, `TEXT`) |
| `aft mac disasm` | `aft mac disasm <file> [-t <4CC>] [--id <int16>] [--max-instructions <n>] [-o <file.s>]` | Disassemble Motorola 68000 code resources (`CODE` 0/segments, `DRVR`, `WDEF`, `CDEF`, `MDEF`, `LDEF`, `INIT`, `cdev`) with Classic Mac A-line OS/Toolbox trap annotations |
| `aft mac icon` | `aft mac icon <file> [-s <16\|32>] [-o <png>]` | Render a file’s Classic Mac icon (`icl8`/`icl4`/`ICN#`/`ics8`/`ics4`/`ics#`) to PNG |
| `aft mac macpaint` | `aft mac macpaint <file> [-o <png>]` | Inspect a Classic MacPaint (`PNTG`) bitmap and optionally export to PNG |
| `aft mac hypercard` | `aft mac hypercard <file> [-c/--card <n>] [--scripts] [--export-png <png>] [--export-scripts <txt>] [--no-overlays]` | Inspect a HyperCard 1.x/2.x (`STAK`) stack, render card PNGs (with optional overlays), and dump HyperTalk scripts |

---

## `aft mcp` — Model Context Protocol server

Expose AfterTalk tools to AI assistants via `stdio` (auto-bridging to the running AfterTalk desktop app when available) or Streamable HTTP. See [Connect an assistant with MCP](/AfterTalk/docs/mcp/).

- **Key flags:** `--profile <all|core|services|p2p|mounts|remote|gui>`, `--read-only`, `--standalone`, `--require-gui`, `--socket <path>`, `--default-interface <iface>`, `--default-transport <kind>`, `--transport <stdio|http>`, `--bind <127.0.0.1>`, `--port <8748>`, `--auth-token-env <VAR>`, `--allow-remote-http`, `--pacing-ms <0>`. `--read-only` and `--profile` always run standalone, because the desktop app has its own settings for both, and cannot be combined with `--require-gui`. `--auth-token-env` must name a variable that is set and not empty.
- **HTTP token:** `--transport http` answers only requests with the header `Authorization: Bearer <token>`. Without `--auth-token-env`, a new token is generated and printed to standard error at each start. A non-loopback `--bind` address needs `--allow-remote-http` and `--auth-token-env`.

```bash
# Headless read-only MCP server over stdio
aft mcp --standalone --profile core --read-only --default-interface eth0
```

---

## `aft update` — Check for updates

Check GitHub Releases against your installed version and print channel-specific upgrade instructions (`macos-dmg`, `mac-app-store`, `debian-apt`, `arch-aur`, `linux-appimage`, `docker`, `source-build`).

- **Flags:** `--json`, `--channel <id>`, `--manifest-url <url>`, `--current-version <semver>`.

---

## Running `aft` as a headless service

### Linux & Raspberry Pi (`systemd`)

Install `aftertalk-cli` from the [APT repository](/AfterTalk/docs/install/#linux) (which lets members of the `aftertalk` group use Ethernet AppleTalk and ports below 1024), then create a systemd service unit:

```ini title="/etc/systemd/system/aftertalk-afp.service"
[Unit]
Description=AfterTalk AppleShare File Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=pi
Environment="AFTERTALK_SERVER_PASSWORD=changeme"
ExecStart=/usr/bin/aft afp serve --tcp --name "Pi AppleShare" --auth-user pi --no-guest --volume /srv/mac-share:Shared
Restart=on-failure
RestartSec=5
SupplementaryGroups=aftertalk

[Install]
WantedBy=multi-user.target
```

Enable and start it:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now aftertalk-afp.service
journalctl -u aftertalk-afp.service -f
```

### macOS (`launchd`)

For background services on macOS without keeping the desktop app open, save a LaunchAgent plist in `~/Library/LaunchAgents/` (using `--mode xpc` if AfterTalk Helper is installed for physical Ethernet access, or standalone for TCP/IP, Retro Proxy, and LToUDP):

```xml title="~/Library/LaunchAgents/com.codebutler.aftertalk.proxy.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.codebutler.aftertalk.proxy</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/AfterTalk.app/Contents/MacOS/aft</string>
    <string>proxy</string>
    <string>serve</string>
    <string>--port</string>
    <string>1984</string>
    <string>--transform</string>
    <string>retro</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
</dict>
</plist>
```

Load it with `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.codebutler.aftertalk.proxy.plist`.

---

## `aft daemon` — Headless daemon & remote management

Run a single supervised multi-service headless daemon (`daemon.json` + `0600` encrypted credential vault) and control it remotely over encrypted P2P WebRTC `"admin"` channels or direct LAN HTTPS/WSS.

Without `--config`, the commands use your own `daemon.json`. If you have none and the daemon was installed with the Raspberry Pi script or the Debian package, they use its settings in `/etc/aftertalk`, which needs `sudo -u aftertalk`.

| Subcommand | Description | Key flags |
| --- | --- | --- |
| `aft daemon init` | Initialize versioned `daemon.json` and `0600` ChaCha20-Poly1305 credential vault. A new configuration has one service, a chat room | `--config <path>`, `--host-name <name>`, `--interface <iface>`, `--force` |
| `aft daemon run` | Run the multi-service daemon supervisor in the foreground (`SIGHUP` hot-reload, `SIGTERM` clean shutdown) | `--config <path>`, `--status-file <path>`, `--interface <iface>`, `--admin-port <port>`, `--admin-bind <host>`, `--listen <host:port>` (an IPv6 address goes in brackets, `[::1]:8749`), `--tls-mode <auto\|custom\|proxy>`, `--tls-cert <pem>`, `--tls-key <pem>`, `--admin-assets-dir <dir>`, `--auto-init` |
| `aft daemon status` | Inspect live running daemon PID, supervised services, peer ID, and LAN endpoint | `--config <path>`, `--status-file <path>`, `--json` |
| `aft daemon config` | Inspect, validate, edit supervised services, and store/read encrypted vault secrets (`path`, `show`, `validate`, `add-service`, `remove-service`, `enable-service`, `disable-service`, `set-secret`, `get-secret`) | `--config <path>`, `--config-json <json>`, `--value-stdin` |
| `aft daemon invite` | Generate a single-use admin key, `aftadmin1…` (persists only `SHA256(secret)`, burned on first use) | `--config <path>`, `--role <admin\|read_only>`, `--label <name>`, `--ttl <seconds>`, `--json` |
| `aft daemon keys` | List or remove the computers that may manage this one (`list`, `revoke <peer-or-fp>`) | `--config <path>`, `--json` |
| `aft daemon remote` | Connect to and control a remote host (`pair`, `status`, `browse`, `upload`, `download`, `afp-check`, `ws-status`, `mount-proxy`). `pair` asks for the key or reads it from `AFTERTALK_ADMIN_KEY` | `--peer <aft1…>`, `--endpoint <host:port\|wss://…>`, `--tls-fingerprint <sha256>`, `--identity-path <json>` |

```bash
# Initialize and run with direct LAN HTTPS/WSS enabled
aft daemon init --host-name "Studio Pi" --interface eth0
aft daemon invite --role admin --label "MacBook Pro"
aft daemon run --listen 0.0.0.0:8749 --tls-mode auto

# Verify remote status over fingerprint-pinned WSS and expose local AFP mount proxy
aft daemon remote ws-status wss://192.168.1.50:8749/ws --peer aft1... \
  --tls-fingerprint AA:BB:... --identity-path ~/.config/aftertalk/client-id.json
aft daemon remote mount-proxy --peer aft1... --endpoint wss://192.168.1.50:8749/ws \
  --tls-fingerprint AA:BB:... --identity-path ~/.config/aftertalk/client-id.json --volume "Vintage"
```

See [Headless Daemon & Remote Control](/AfterTalk/docs/remote-daemon/) for full setup, Browser Admin GUI (`/admin/`), and Raspberry Pi appliance packaging.
