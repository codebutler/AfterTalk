# AfterTalk `aft` CLI Cheat Sheet

Verified cheat sheet for all `aft` subcommands from `Sources/AfterTalkCLI/`. Run `aft <subcommand> --help` for full option details.

## Global Options, Transports & Credentials

- **Global options (all commands):** `-l, --log-level <none|trace|debug|info|notice|warning|error|critical>`, `-m, --mode <standalone|xpc>` (`xpc` uses the macOS AfterTalk Helper), `--recv-interface <iface>`.
- **Common AppleTalk transport flags (`talk`, `afp`, `print`, `ppc`, `ana`, `timbuktu`):**
  - `-i, --interface <iface>` (EtherTalk, e.g. `en0`, `eth0`, `vmenet0`)
  - `--ltoudp` / `--ltoudp-group <group[:port]>` (zero-privilege LocalTalk over UDP multicast)
  - `--serial-device <path>` (TashTalk USB LocalTalk)
  - `--aurp <host[:port]>` / `--aurp-local-port <387>` (AURP tunnel)
  - `--transport <ethertalk|ltoudp|tashtalk|aurp|tcp|udp>`
- **Passwords (never pass on command line):** Use `--password-stdin` or env vars `AFTERTALK_PASSWORD`, `AFTERTALK_NEW_PASSWORD`, `AFTERTALK_SERVER_PASSWORD`, `AFTERTALK_ARAP_PASSWORD`.

---

## `aft talk` — Discovery, Diagnostics & Dial-In

- `aft talk discover` — NBP (`--all`, `--type`, `--name`, `--zone`), `--slp`, `--include-slp`, `--bonjour`, `--include-bonjour`, `--watch`, `--timeout`
- `aft talk zones` — List AppleTalk router zones via RTMP/ZIP (`--local-only`)
- `aft talk resolve <target>` — Resolve NBP name or `net.node` to MAC address via AARP
- `aft talk ping <target>` — AEP Echo ping (`-c/--count`, `--interval`, `-s/--size`, `-t/--timeout`)
- `aft talk sniff` — Live AppleTalk dissector (`--filter aarp,rtmp,zip,nbp,atp,asp,pap,aep,adsp,ddp`, `-c/--count`, `--hex`)
- `aft talk dialin` *(alias: `arap`)* — Auto-detecting ARAP 1.0/2.0 & PPP dial-in server (`--list-serial-ports`, `--serial`, `--tcp-port`, `--protocol auto|arap|ppp`, `--user`, `--password-stdin`, `--bridge-port`)

```bash
aft talk discover --interface en0 --all
aft talk discover --slp
aft talk ping --interface en0 "Power Mac G4" --count 4
aft talk sniff --interface en0 --filter nbp,asp,zip --hex
```

## `aft afp` — File Sharing Client, Server & Mounts

- `aft afp connect` — Connect interactively or run one command (`-H/--host`, `-p/--port`, `-u/--user`, `--password-stdin`, `-g/--guest`, `--uam`, `-v/--volume`, `--list-volumes`, `-c/--command`, `--read-only`).
  - **REPL commands:** `ls [-a|-l|-U]`, `cd`, `get`, `put`, `cat`, `stat`, `size`, `df`, `mkdir`, `mv`, `rm`, `resdump`, `settype`, `detecttype [-a]`, `ldetecttype [-a]`, `dtdb`, `passwd`, `help`, `quit`.
- `aft afp serve` — Run headless AFP 1.1–3.2 server (`-v/--volume <path:Name>`, `--name`, `--interface`, `--tcp`, `--tcp-only`, `--tcp-port 548`, `--auth-user`, `--no-guest`, `--read-only`).
- `aft afp passwd` — Change remote AFP password (`-H/--host`, `-u/--user`, `--uam`; reads `AFTERTALK_PASSWORD` & `AFTERTALK_NEW_PASSWORD`).
- `aft afp mount <mount-point>` — Mount AFP volume via Linux FUSE 3 (on macOS 26+, use `mount -F -t aft`).

```bash
aft afp connect --host 192.168.1.50 --user alex --password-stdin --volume "Macintosh HD" --command "ls -la"
AFTERTALK_SERVER_PASSWORD="secret" aft afp serve --interface en0 --tcp --auth-user alex --no-guest --volume "$HOME/Shared:Shared"
```

## `aft ppc` — Program Linking & AppleScript

- `aft ppc hosts` — Discover `PPCToolBox` hosts via NBP
- `aft ppc list <host>` — List linkable running apps (`IPCListPorts`; accepts NBP name, `net.node.socket`, or `eppc://host[:3031]`)
- `aft ppc dictionary <host> <app>` — Fetch & decode live `aete` scripting dictionary (`-u/--user`, `--password-stdin`)
- `aft ppc eval <script>` / `aft ppc run <file|->` — Evaluate AppleScript remotely (`--host`, `--check-only`, `--event-log`, `--pretty/--no-pretty`)
- `aft ppc action <host> <restart|shutdown|sleep|empty-trash|quit|open>` — Built-in Finder/app actions (`--app`)
- `aft ppc send <host> <app> <class> <id>` — Send raw 4CC Apple Event (`--direct-text`, `--direct-int`, `--direct-type`, `--no-reply`)

```bash
aft ppc hosts --interface en0
aft ppc eval --host eppc://192.168.1.50 --user alex --password-stdin \
  'tell application "Finder" to get name of every disk'
```

## `aft ana` & `aft timbuktu` — Remote Control

- **`aft ana`** (ANA 3.6–4.0 & ARD 1.0–1.2; `--transport ethertalk|udp`, `--port 3283`, `--password-stdin`):
  - Discovery & inspection: `list` (`--all-zones`, `--target`), `status`, `privileges`, `info`, `ping`
  - Screen & input: `observe <host> --out <png>` (`--control`, `--click <x,y>`), `input <host> --action <move|click|double-click|drag|key|type>`, `share-screen` (`--list-sources`, `--image`, `--display`, `--window`, `--fps`, `--duration`)
  - Files & apps: `copy <host> <paths...> --dest <desktop|top|system|extensions|control-panels|preferences|apple-menu|documents|fonts|startup|shutdown|HFS:Path>` (`--replace`, `--open`), `launch`, `quit`, `rename`, `empty-trash`
  - Chat, audio & power: `message`, `chat`, `announce` (`--file`, `--chime`, `--tone`, `--codec`), `talk`, `lock`, `unlock`, `logout`, `restart`, `shutdown`, `sleep`, `wake`, `wol <mac>`
- **`aft timbuktu`** (Timbuktu Pro 3–5; `--transport ethertalk|tcp`, `--port 407`, `-u/--user`, `--password-stdin`):
  - `list`, `info <host>`, `observe <host> -o <png>` (`--settle-ms`), `input <host>` (`--click`, `--double-click`, `--move`, `--type`, `--press-return`, `--before-out`, `--after-out`, `--wait-ms`), `flashnote <host> <message>` (`--attach`)

```bash
aft ana list --interface en0 --all-zones
aft ana observe --transport udp 192.168.1.50 --password-stdin --out mac9.png
aft ana copy --interface en0 "Power Mac G4" ./Installer.bin --dest desktop --open
aft timbuktu observe --interface en0 "Quadra 650" -o quadra.png
```

## `aft print` — AppleTalk PAP & LPR Printing

- `aft print list` *(alias: `discover`)* — Discover printers & query PAP status (`--type laserwriter|imagewriter|lq|deskwriter|epson|sc880|bjc4550|csw4500|csw6500|stylewriter|lw300`)
- `aft print status <printer>` — Query live PAP status string
- `aft print send <file> -p <printer>` — Send `.ps`, `.pdf`, `.txt`, image, or raw stream, also to a StyleWriter or LaserWriter 300 that a Mac shares (`--type`, `--color`)
- `aft print serve` — Host virtual AppleTalk printers & optional LPR (`--type ...|all`, `--green-bar`, `--output-dir`, `--output-format pdf|png|raw`, `--cups-printer`, `--lpr`, `--lpr-only`)
- `aft print cups` — List local CUPS queues

## `aft mac` — Classic Mac Archives, Disk Images & Resources (Offline)

- `aft mac inspect <file>` — Summarize `.bin`, `.hqx`, `.sit`, HFS/DC42/NDIF disk images, AppleDouble, or resource forks
- `aft mac encode <input> -o <out> -f <macbinary|binhex>` — Preserve forks & FinderInfo (`--macbinary-version 1|2|3`, `--type`, `--creator`)
- `aft mac decode <input> [-o <dir>]` — Extract `.bin`, `.hqx`, or `.sit` preserving forks & FinderInfo
- `aft mac diskimage list <image> [-p <path>]` / `aft mac diskimage extract <image> <innerPath> [-o <out>]`
- `aft mac resources <file> [-t <4CC>] [--id <int16>]` — List or decode resources (`vers`, `STR `, `STR#`, `TEXT`, `PICT`, `snd `, `styl`)
- `aft mac icon <file> [-s 16|32] [-o <png>]` — Render Classic Mac icon to PNG

## Networking, Services, MCP & Updates

- **`aft router start`** — Phase 2 AppleTalk Router (`-p/--port <iface:start-end:zone|iface:nonseed|ltoudp:net:zone|tashtalk@dev:net:zone>`, `--aurp-peer`, `--aurp-passive`)
- **`aft proxy serve|http|tls`** — Retro HTTP Proxy (`-p 1984`, `--transform passthrough|retro|wayback`, `--wayback-date`) & TLS Bridge (`--list-presets`, `--preset irc|imaps|pop3s|smtps|smtp-starttls|nntps`, `-f/--forward`)
- **`aft macip start`** — Userspace NAT MacIP Gateway (`-i/--interface`, `--subnet`, `--dns`, `--zone`)
- **`aft p2p`** — Serverless Internet Peering (`id`, `invite`, `trust`, `approve`, `ignore`, `cancel`, `permissions`, `share-acl`, `revoke`, `block`, `unblock`, `directory`, `status`, `export`, `import`, `run`)
- **`aft chat serve|rooms|join|send`** — Chat rooms for classic Macs with GlobalTalk Chat (`--name`, `--computer-name`, `--zone`, `-i/--interface`, `--transport ethertalk|ltoudp|aurp`)
- **`aft daemon`** — Headless daemon that runs several services from one `daemon.json` (`init`, `run`, `status`, `invite`, `keys list|revoke`, `remote pair|status|browse|upload|download|…`; `-c/--config`, `--json`)
- **`aft time serve|query`** — TimeLord (ATP) & SNTP/NTP (UDP 123) time server/client
- **`aft netboot serve|list|shadows`** — Classic Mac NetBoot 1.0/2.0 server (`--images-dir`, `--clients-dir`, `--enable-netboot1`)
- **`aft mcp`** — MCP server (`--standalone`, `--require-gui`, `--profile all|core|services|p2p|mounts|remote|gui`, `--read-only`, `--transport stdio|http`, `--port 8748`, `--default-interface`)
- **`aft update`** — Check GitHub Releases & print channel-specific upgrade instructions (`--json`)
