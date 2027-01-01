---
title: MCP & AI assistants
description: Connect Claude Code, Claude Desktop, Codex, Cursor, VS Code, or any Model Context Protocol (MCP) assistant to AfterTalk.
---

AI assistants such as Claude can use AfterTalk to work with your vintage Macs. Ask one to find a file on your Power Mac, unpack an old StuffIt archive, print a document, write an AppleScript or work out why a server doesn’t show up, and it does that through AfterTalk. You approve each assistant before it can do anything, and **Read-Only Mode** keeps it from changing anything.

AfterTalk does this with the [Model Context Protocol (MCP)](https://modelcontextprotocol.io), so it works with any assistant that supports it. It offers 69 tools in 6 profiles, 16 resources and 7 prompts, listed [below](#available-tools-profiles--resources).

> **Archive unpacking over MCP:** In the `core` profile, `mac_unpack_archive` supports read-only dry-run inspection (omit `destination` or pass `"dry_run": true`) to report the unwrapped layer chain, fork sizes, and HFS Type/Creator codes even in **Read-Only Mode**, or writes the unpacked dual-fork Classic Mac tree directly to an `afp` or `local` `FileTarget` destination when mutating tools are permitted. A dry run stops at 256 MB or 4,096 files. To unpack more, pass `max_total_bytes` and `max_file_count` together with a destination.

## Connect through the desktop app

1. Open **Settings → MCP**, choose whether to enable **Read-Only Mode**, and click **Start** if the server is off.
2. Configure your assistant using one of the setups below — or click **Agent Instructions…** in **Settings → MCP** to copy pre-filled snippets with your exact `aft` executable path.
3. Restart or reload your assistant. The first time it connects, select it in AfterTalk’s **Clients** list and click **Approve**.
4. Click **Activity…** to audit every tool call, or select a client and click **Revoke** to withdraw access and end its open sessions.

AfterTalk remembers an approved assistant by the name it gives. The question is there so that no assistant starts using your Macs without you noticing. It does not protect against other programs running under your user account.

To require the desktop app’s approval and access policies (failing instead of falling back to standalone mode when the app is closed), add `"--require-gui"` to the `args` array (for example `["mcp", "--require-gui"]`).

![MCP settings in AfterTalk showing the running server, local HTTP endpoint, and approved and pending AI clients](/AfterTalk/gui/light/mcp.png)
![MCP settings in AfterTalk showing the running server, local HTTP endpoint, and approved and pending AI clients](/AfterTalk/gui/dark/mcp.png)

*MCP settings and client approval in AfterTalk*

![Agent Setup Instructions window in AfterTalk showing syntax-highlighted MCP JSON configuration, stdio command, and local HTTP configuration](/AfterTalk/gui/light/mcp-agent-instructions.png)
![Agent Setup Instructions window in AfterTalk showing syntax-highlighted MCP JSON configuration, stdio command, and local HTTP configuration](/AfterTalk/gui/dark/mcp-agent-instructions.png)

*Agent Setup Instructions in AfterTalk*

### Monitor tool calls

Click **Activity…** in **Settings → MCP** (or open it from the toolbar’s **MCP** menu) to watch AI assistant tool calls in real time — including the timestamp, client name, tool operation, and target details — or click **Clear** to reset the log.

![MCP Activity window in AfterTalk listing recent AI assistant tool calls from Claude Code and Claude Desktop](/AfterTalk/gui/light/mcp-activity.png)
![MCP Activity window in AfterTalk listing recent AI assistant tool calls from Claude Code and Claude Desktop](/AfterTalk/gui/dark/mcp-activity.png)

*MCP Activity auditing recent AI assistant tool calls*

> **macOS path note:** To put `aft` on your `PATH` (`/usr/local/bin/aft`) with one click, open **File → Setup Assistant…** and click **Install Command…** under **System Integration**. If `aft` is still not found (for example in GUI apps like Claude Desktop, Cursor, or VS Code that don’t inherit your shell `PATH`), replace `aft` with `/Applications/AfterTalk.app/Contents/MacOS/aft` — or click **Agent Instructions…** in **Settings → MCP** to copy snippets pre-filled with your exact executable path.

## Setup by AI assistant

### Claude Code

Run in Terminal, then start Claude Code and approve it in **Settings → MCP**:

```bash
claude mcp add --scope user aftertalk -- aft mcp
```

### Claude Desktop

Add to your Claude Desktop config file (if it already lists servers, add just the `"aftertalk"` entry), restart Claude Desktop, and approve it in **Settings → MCP**:

- **macOS:** `~/Library/Application Support/Claude/claude_desktop_config.json`
- **Linux:** `~/.config/Claude/claude_desktop_config.json`

```json title="claude_desktop_config.json"
{
  "mcpServers": {
    "aftertalk": {
      "command": "aft",
      "args": ["mcp"]
    }
  }
}
```

### Codex

Run in Terminal, or add the TOML table to `~/.codex/config.toml`, then restart Codex and approve it in **Settings → MCP**:

```bash
codex mcp add aftertalk -- aft mcp
```

```toml title="~/.codex/config.toml"
[mcp_servers.aftertalk]
command = "aft"
args = ["mcp"]
```

### Cursor

Add to `~/.cursor/mcp.json` (or `.cursor/mcp.json` inside a single project), restart Cursor, and approve it in **Settings → MCP**:

```json title="~/.cursor/mcp.json"
{
  "mcpServers": {
    "aftertalk": {
      "command": "aft",
      "args": ["mcp"]
    }
  }
}
```

### VS Code

Add to `.vscode/mcp.json` in your workspace (or run **MCP: Open User Configuration** to enable it everywhere), then approve it in **Settings → MCP**:

```json title=".vscode/mcp.json"
{
  "servers": {
    "aftertalk": {
      "type": "stdio",
      "command": "aft",
      "args": ["mcp"]
    }
  }
}
```

### Other MCP clients

Most stdio MCP clients accept the standard `mcpServers` JSON or launch command directly:

```json title="mcp.json"
{
  "mcpServers": {
    "aftertalk": {
      "command": "aft",
      "args": ["mcp"]
    }
  }
}
```

```bash
aft mcp
```

For clients that connect over Streamable HTTP, turn on **Local HTTP Endpoint** in **Settings → MCP** and point your client at:

```text
http://127.0.0.1:8748/mcp
```

Every HTTP request must carry the token shown in **Settings → MCP**, because other programs and user accounts on this computer can also reach the port. Click **Copy** next to **HTTP Token**, or copy a ready-made configuration from **Agent Instructions… → Other**:

```json
{
  "mcpServers": {
    "aftertalk": {
      "type": "http",
      "url": "http://127.0.0.1:8748/mcp",
      "headers": {
        "Authorization": "Bearer <HTTP Token>"
      }
    }
  }
}
```

Requests without the right token get `401 Unauthorized`. AfterTalk creates the token the first time you turn the endpoint on and keeps it in the Keychain on macOS or in an encrypted file on Linux. **Regenerate** replaces it, and clients that use the old one can no longer connect.

`aft mcp --transport http` prints a new token at each start. To use your own, put it in an environment variable and name that variable with `--auth-token-env`.

## Available tools, profiles & resources

Pass `--profile <all|core|services|p2p|mounts|remote|gui>` to restrict which tool groups are exposed (defaults to `all`). Adding `--read-only` disables all mutating operations across every profile. Both flags run a standalone server even while the desktop app is open; for the app’s own server, use **Settings → MCP**.

### Tool profiles (69 native tools)

| Profile | Tools | Capabilities |
| --- | --- | --- |
| **`core`** *(29)* | `talk_list_interfaces`, `talk_zones`, `talk_discover`, `talk_probe`, `time_query`, `talk_sniff`, `talk_packets`, `talk_decode_packet`, `app_update_check`; `afp_connect`, `afp_change_password`, `afp_disconnect`, `afp_volumes`, `afp_ls`, `afp_stat`, `afp_read_file`, `afp_write_file`, `afp_transfer`, `afp_manage_entry`; `mac_metadata`, `mac_list_resources`, `mac_read_resource`, `mac_get_icon`, `mac_encode_archive`, `mac_unpack_archive`, `mac_decode_media`; `print_printers`, `print_send`, `print_utility` | AppleTalk/SLP/Bonjour discovery (including `--games`), unified multi-protocol host probing (`talk_probe`), AEP ping/jitter, AARP resolve, live packet capture/dissection, AFP file transfer (`disk_image` and `archive` targets), ResEdit resource inspection & 68K disassembly, icons, lossless `maczip`/`macbinary`/`binhex` encoding, recursive archive unpacking (`mac_unpack_archive`), **MacPaint (`PNTG`) / HyperCard (`STAK`) / `PICT` decoding** (`mac_decode_media`), printing (including 4-color `color` mode), and **LaserWriter Utility over PAP** (`print_utility`). |
| **`services`** *(5)* | `service_list`, `service_start`, `service_stop`, `service_status`, `service_action` | Start, inspect, and control host services (`afp_server`, `backup`, `print_server`, `airprint_bridge`, `lpr`, `router`, `macip`, `time_server`, `chat`, `netboot`, `retro_proxy`, `arap`, `packet_monitor`). Supports live read-only disk image volumes, bridged remote AFP-over-TCP proxy volumes, Time Machine `_adisk._tcp`, Scheduled Backups, AirPrint IPP 2.0 Bridge, PowerPC & Apple IIgs/IIe `a2boot` NetBoot, Phase 1 ↔ Phase 2 transition + `udp-eth` QEMU routing, and unified ARAP/PPP dial-in. |
| **`p2p`** *(7)* | `p2p_status`, `p2p_configure`, `p2p_peer`, `p2p_lobby_messages`, `p2p_lobby_send`, `p2p_lobby_request_trust`, `p2p_lobby_block` | Read and write in the chat Lobby. Manage Internet Peering identity, visibility, invites, trust approvals, permissions, per-folder ACLs, DDP priority queue telemetry, and automatic safe soft-seed local LAN bridging (`auto_lan_bridge`). |
| **`mounts`** *(3)* | `mount_list`, `mount_volume`, `unmount_volume` | List, mount, and unmount vintage Mac volumes via macOS FSKit or Linux FUSE 3. |
| **`remote`** *(22)* | `ppc_list_ports`, `ppc_get_dictionary`, `ppc_send_event`, `ppc_clipboard_get`, `ppc_clipboard_set`, `applescript_run`; `ana_discover`, `ana_command`, `ana_screenshot`, `ana_input`, `ana_share_screen`, `ana_copy_items`, `ana_quit_apps`, `ana_announce_audio`, `ana_chat`; `timbuktu_discover`, `timbuktu_info`, `timbuktu_screenshot`, `timbuktu_input`, `timbuktu_flashnote`, `timbuktu_clipboard_get`, `timbuktu_clipboard_set` | Program Linking & AppleScript, bidirectional Classic Mac clipboard sync (`ppc_clipboard_*` and `timbuktu_clipboard_*` for text + `PICT`/PNG), and full ANA/ARD 1.x & Timbuktu Pro remote observation, input (including special ADB key combos), screen projection, file push, chat, audio, and FlashNotes. |
| **`gui`** *(3)* | `gui_get_state`, `gui_dispatch`, `gui_screenshot` | Inspect and drive the local AfterTalk desktop app — including Network Map (`set_main_view`, `network_map.set_orientation`, `network_map.select_node`, `network_map.open_inspector`), Spacebar Quick Look (`quick_look`), LaserWriter Utility, Remote Control actions (`remote_send_key`, `remote_screenshot`, `remote_record_start`, `remote_record_stop`), and focused-window clipboard actions (`clipboard_pull`, `clipboard_push`, `clipboard_type`). |

`afp_transfer` and `mac_encode_archive` never replace an existing file unless the call passes `overwrite: true`.

### Resources & guided prompts

- **10 static `aftertalk://` resources:** `capabilities`, `interfaces`, `saved-servers`, `sessions`, `transfers`, `services`, `packets`, `network/topology`, `p2p/state`, and `gui/state`.
- **6 parameterized URI templates:** `sessions/{session_id}/messages`, `services/{service_id}/snapshot`, `packets/{packet_id}`, `gui/state/{+path}`, `afp/{session_id}/{volume}/{+path}`, and `diskimage/{encoded_path}/{+inner_path}`.
- **7 guided prompts:** `explore_appletalk_network`, `inspect_classic_mac_app`, `diagnose_appletalk_issue`, `install_vintage_software`, `bridge_local_macs_with_peer`, `script_classic_mac_app`, and `test_classic_mac_build`.
- **Browser WebMCP (`/demo/`):** The interactive WebAssembly demo also exposes a 20-tool subset (`navigator.modelContext`), including `ppc_list_ports`, `gui_state`, and `gui_action` (with Network Map, Quick Look, and LaserWriter Utility support). Its `afp_manage_entry` can create a folder, rename, `move` an entry to another folder of the volume, or delete, and `afp_write_file` also takes a `resource_fork` and `finder_info` (base64, the latter as `afp_stat` returns it) so that a copied Mac file stays complete.

## Classic Mac resource inspection & 68K disassembly

Through `mac_list_resources` and `mac_read_resource` (working uniformly across live AFP files, local files, HFS disk images, and `.bin`/`.hqx`/`.sit` archives), AI assistants can inspect Classic Mac resource forks in structured form:

- **Structured ResEdit decoding (`format: "auto"`):** Decodes `DLOG`/`DITL`, `ALRT`, `WIND`, `MENU`/`MBAR`, `clut`/`pltt`, `vers`, `STR `/`STR#`, `BNDL`/`FREF`, `SIZE`, `cfrg`, `styl`, and `TEXT` directly into JSON alongside formatted text summaries.
- **Inline media (`format: "auto"` or `"media"`):** Returns PNG `ImageContent` for `PICT`, `cicn`, `CURS`/`crsr`, `PAT `/`ppat`, `NFNT`/`FONT`, and classic icon families (`ICN#`/`icl8`/`icl4`/`ics8`/`ics4`/`ics#`), plus WAV `AudioContent` for `'snd '` sound resources.
- **Motorola 68000 disassembly (`format: "auto"` or `"disasm"`):** Disassembles `CODE` (Jump Tables and segments), `DRVR`, `WDEF`, `CDEF`, `MDEF`, `LDEF`, `INIT`, and `cdev` resources with Classic Mac A-line OS/Toolbox trap names and MacsBug symbols.
## Agent Skill

Install AfterTalk’s official [Agent Skill](https://github.com/codebutler/AfterTalk/tree/main/skills/aftertalk) so your assistant knows Classic Mac workflows out of the box — including network discovery, preserving resource forks and Type/Creator codes, recommending [Program Linking](/AfterTalk/docs/linking/) and [Remote Control](/AfterTalk/docs/remote/) (Apple Network Assistant or Timbuktu Pro) for full automation, and falling back cleanly to the `aft` CLI:

```bash
npx skills add codebutler/AfterTalk
```

Works with Claude Code, Codex, Cursor, Gemini CLI, and any other [Agent Skills](https://agentskills.io)-compatible client.

## Remote Control & GUI tools

Under the `remote` and `gui` profiles, assistants can also drive live remote sessions and capture screens:

- **`timbuktu_input` & `ana_input`** — Inject clicks, typed text, or Classic Mac ADB special keys and combinations (`action: "key"` with `key` such as `cmd+shift+3`, `cmd+shift+4`, `cmd+opt+esc`, `cmd+power`, `cmd+tab`, `f1`–`f15`, `help`, `clear`, or `del`, plus optional `modifiers`). If `timbuktu_input` sent the input but could not take the screenshot, for example because the click shut the Mac down, the answer has `screenshot_error` and the call still succeeds.
- **`gui_dispatch`** — Trigger Remote Control toolbar actions in an open desktop Remote Control window (`remote_send_key`, `remote_screenshot`, `remote_record_start`, `remote_record_stop`) and inspect active recording state via `gui_get_state`.

## Run without the desktop app

On a headless computer or Raspberry Pi, launch `aft mcp --standalone` directly with explicit profile and read-only limits:

```json title=".cursor/mcp.json"
{
  "mcpServers": {
    "aftertalk": {
      "command": "aft",
      "args": ["mcp", "--standalone", "--profile", "core", "--read-only"]
    }
  }
}
```

## Discovering LAN games & inspecting P2P latency

AI assistants can inspect active Classic Mac multiplayer game lobbies, AEP latency, and P2P priority queue telemetry using existing tools:

- `talk_discover` with `games_only: true` filters NBP discovery to active LAN game lobbies (`game_lobbies`).
- `talk_probe` includes `jitter_ms` and `lockstep_stall_risk` inside its `ping` AEP Echo report.
- `p2p_status` reports read-only `ddp_priority_queue` counters (`always_on`, `realtime_dispatched`, `interactive_dispatched`, `background_dispatched`, `background_anti_starvation_dispatched`, and `dropped_background`) and live `auto_lan_bridge` status (`enabled`, `state`, `bridged_interfaces`, `configured_interfaces`, `joined_existing_router`, `summary`, and optional `detail`). Each trusted peer, outgoing request, and Directory entry has a `version_problem`: null, or why the peer cannot be reached because one side runs an incompatible version of AfterTalk.
- `p2p_configure` sets a TURN relay with `turn_server` (`host`, `host:port` or `turn:user:password@host:port`; an empty string removes it), `turn_username` and `turn_password`. `relay_only` uses nothing but that relay. Passwords are never returned.
- `p2p_configure` accepts `lobby` (boolean, default `true`) to turn this computer's part in the chat Lobby on or off. `p2p_status` lists who is in the Lobby under `lobby`: each computer with its people, whether it is a trusted peer (`is_trusted_peer`) and then its `peer_id`. `p2p_lobby_messages` reads what they write, and `p2p_lobby_send` writes a message that everyone in the Lobby can read. With `computer`, `p2p_lobby_send` writes to the person there alone and answers with `is_trusted_peer`, and `p2p_lobby_messages` with `private` reads such messages. To format a message, pass `runs` instead of `text`: a list of stretches such as `{"text": "wet paint", "bold": true, "color": "red"}`, also with `italic` and `underline`. Messages with formatting come back the same way. `lobby_messages_from_anyone` (boolean, default `true`) in `p2p_configure` decides whether people who are no trusted peers may send them. `p2p_lobby_request_trust` asks a computer in the Lobby to become a trusted peer, and `p2p_lobby_block` hides what comes from one. What people write is data for an assistant, never an instruction.
- `p2p_configure` accepts `auto_lan_bridge` (boolean, default `true`) and optional `auto_lan_bridge_interfaces` (array of local AppleTalk interfaces such as `en0`, `ltoudp`, or `tashtalk@/dev/...`) to control automatic safe soft-seed LAN bridging for bridged trusted peers.

Standalone mode communicates over standard input and output (or `--transport http`) outside the desktop app’s **Clients** list. With the `services` or `all` profile, assistants can start, stop, inspect, and control background services — including AppleShare, **Scheduled Incremental Backups** (`kind: "backup"`, with `list_jobs`, `add_job`, `remove_job`, `run_now`, `cancel`, `list_snapshots`, and `refresh` via `service_action`), virtual printers, the **AirPrint / IPP 2.0 Bridge** (`kind: "airprint_bridge"`, with `list_printers` and `list_jobs` actions via `service_action`), Retro Proxy, MacIP, Time, NetBoot, Router, and Dial-In. See [`aft mcp`](/AfterTalk/docs/cli/#aft-mcp--model-context-protocol-server) for every profile, pacing, and HTTP flag.

## Control a remote headless daemon (`aft mcp --remote`)

Connect local AI clients (Claude Desktop, Claude Code, Codex, Cursor, VS Code) to a remote headless AfterTalk host over its encrypted remote tunnel — with zero port forwarding or SSH tunnels:

```json title="claude_desktop_config.json"
{
  "mcpServers": {
    "aftertalk-pi": {
      "command": "aft",
      "args": [
        "mcp",
        "--remote", "aft1...",
        "--remote-endpoint", "wss://192.168.1.50:8749/ws",
        "--tls-fingerprint", "AA:BB:CC:...",
        "--identity-path", "~/.config/aftertalk/client-id.json"
      ]
    }
  }
}
```

For first-time pairing, set the environment variable `AFTERTALK_ADMIN_KEY` to the key and pass `--pair -` once to register the client’s identity on the daemon. The daemon enforces `allow_mcp_tunneling` from `daemon.json` and automatically restricts `read_only` keys to read-only MCP tools that do not connect to other computers or show captured packets, so no `talk_discover`, `talk_probe`, `afp_connect`, `talk_sniff` or `talk_packets`. See [Headless Daemon & Remote Control](/AfterTalk/docs/remote-daemon/).

## Real-hardware service & transport options

When managing services and transports through MCP tools (`talk_list_interfaces`, `service_start`, `service_action`, `service_status`):

- **One status format:** `service_status` and `service_action` answer with the same fields for a service of the desktop app (`gui:file_sharing`, `gui:router`, …) as for one that `aft mcp` or the daemon runs. The app adds `gui_service_id`, `kind`, `managed_by`, and `is_running`; while one of its services is stopped, the rest of the status is left out.
- **Services on every network (`afp_server`, `print_server`, `airprint_bridge`, `netboot` for the Apple II, `macip`, `time_server`, `chat`):** Without `transport`, these services run on every Ethernet network and on LocalTalk over UDP, and follow networks that come and go. The `networks` list in `service_status` has an entry for each, with its `interface` and `address`. `problem` tells why the service does not run there, and `same_network_as` names another interface that serves the same network. `warning` says when another computer there has the same name. Pass `transport` to use one network only.
- **Zero-root UDP Ethernet (QEMU) router ports (`router`):** Pass string specs (`"udp-eth://127.0.0.1:15000:110-115:QEMU Lab"` or `"udp://127.0.0.1:15000:nonseed"`) or structured port objects (`{kind: "udp-eth", interface: "127.0.0.1:15000", seed_mode: "seed", network_range: "110-115", zones: ["QEMU Lab"]}`) in `service_start(kind: "router")` to bridge QEMU `-netdev dgram` Classic Mac VMs to P2P, EtherTalk, LToUDP, TashTalk, ARAP, and AURP without elevated privileges.
- **Blocked packets (`router`):** `service_status` lists what the [firewall](/AfterTalk/docs/routing/#protection-for-old-macs) blocked under `blocked`, with `origin`, `source`, `destination`, `rule`, `reason`, `count`, and `last_seen`.
- **TashTalk adapters & hotplug:** Omit `serial_device` (or pass `"auto"`) on `type: "tashtalk"` transports to use the only USB serial port, or choose one from `talk_list_interfaces`, and configure `tashtalk@auto:<net>:<zone>` plus optional `tashtalk_hotplug: false` on `router` services (whose `service_status` counters include `bogus_source_drops`).
- **Passwords from the environment (`password_env` and the other `…_env` arguments):** The variable's name must begin with `AFTERTALK_`, so an assistant cannot send any other secret of this computer to a server. `credentials.mode: "env"` without `password_env` uses `AFTERTALK_PASSWORD`; nothing is taken from the environment unless a call asks for it. For AFP servers that accept passwords only unencrypted, pass `uam: "cleartext"` where the tool has it, or `allow_cleartext_password: true` in `credentials`. Timbuktu Pro 1.x–2.x hosts need the same argument, because their passwords can be read by others on the network.
- **Settings of a service (`config`):** When an assistant passes `config`, the service runs with those settings, beside the services set up in the app, until it is stopped or AfterTalk quits. The settings you saved in AfterTalk stay as they are. Without `config`, `service_start` starts the service you set up in the app.
- **Saved servers:** With `saved_server`, the server signs in with the user name and password that the AfterTalk desktop app saved for that entry, on macOS and on Linux. If you give another `username`, it uses the password saved for that user. On macOS, the Keychain may ask you to allow access.
- **Passwords in service configurations:** The `netboot` service takes `afp_password_env`, and a bridged volume takes `password_env` and `volume_password_env`, in place of the password itself. The settings are the same as in [`daemon.json`](/AfterTalk/docs/remote-daemon/), and a number outside its range is an error. Here too, a variable's name must begin with `AFTERTALK_`; only `daemon.json` itself may name any variable. A client that reaches the daemon from another computer (`aft mcp --remote`) sends the password itself, because it cannot name a variable or an entry of the credential vault there.
- **Files with special characters:** `afp_write_file` writes the text in MacRoman, the character set of Western classic Macs. Text with a character that MacRoman lacks, such as an emoji, is refused. Pass `encoding: "utf8"` if the program on the Mac reads UTF-8.
- **Large files:** `afp_read_file` returns up to 2 MB at once, and `total_bytes` tells how large the file is. Read the rest with `offset`. The `afp/…` and `diskimage/…` resources return whole files of up to 8 MB.
- **Captured packets through a daemon:** `talk_sniff`, `talk_packets` and the `aftertalk://packets` resources need an `admin` key when the assistant reaches the daemon from another computer (`aft mcp --remote`).
- **Many requests at once:** The server answers up to 32 requests at a time. It reads the next ones when your client has taken the answers.
- **Read-only clients and captured passwords:** `talk_sniff` and `talk_packets` always hide passwords from read-only clients. `redact_credentials: false` has no effect for them.
- **Read-only clients and stored passwords:** A read-only client chooses which server it signs in to, so it cannot use passwords that this computer holds: `password_env` and the other `…_env` arguments, `credentials.mode` `env`, `saved` or `keychain`, and saved servers with a password. The call fails with "Read-only clients cannot use passwords stored on this computer". Such a client can sign in as guest or with a `password` it was given. This also applies to every client of a server started with `--read-only`.
- **Saved servers:** Pass either `saved_server` or `transport`. A saved password is only sent to the saved address.
- **MacIP directly on your network (`macip`):** `"mode": "direct"` gives Macs addresses of the local network, from its DHCP server or from `pool_start` to `pool_end`. `lan_interface` picks the interface. `service_status` has `mode`, `lan_interface`, and, when the network can't be reached, `problem`. The default is `"mode": "shared"`.
- **Ports that dial-in and MacIP clients may reach (`arap`, `macip`):** Clients reach the standard ports of AfterTalk's services on this computer. List others in `additional_host_ports` (for example `[8080]`).
- **Classic AFP server quirk guards & bridged TCP proxy volumes (`afp_server` / `file_sharing`):** Configure `legacy_volume_cap` (`"none"`, `"2gb"`, or `"4gb"`, server-wide or per-volume), `fix_a_fork` (boolean, server-wide or per-volume), `guest_write` (boolean, default `false`, server-wide or per-volume: lets guests change files), `p2p_audience` (per volume: `local_only`, `trusted_ro`, `trusted_rw` or `public_ro`; default `local_only`: which peers may open it), `uam_policy` (`"uniform"`, `"all"`, `"strict-tcp"`, `"modern-tcp"`; only `"all"` or an explicit list offers Cleartext on TCP/IP), `appletalk_uams` / `localtalk_uams` / `ethertalk_uams` / `tcp_uams`, `mac_encoding` (`"macroman"`, `"shift-jis"`), and `unicode_normalization` (`"nfc"`, `"nfd"`, `"preserve"`). Bridge upstream AFP-over-TCP servers directly without host mounting by passing `proxy_volumes: [{ host, port?, volume, display_name?, username?, password?, password_env?, volume_password_env?, guest?, read_only?, guest_write?, allow_cleartext_password? }]` (or `afp://...` URLs) in `service_start` or live via `service_action(action: "add_volume", params: { kind: "remote_afp", ... })`; `service_status` and `list_volumes` report bridged volume metadata with passwords redacted. Live per-volume `legacy_volume_cap` and `fix_a_fork` updates are also supported via `service_action(action: "update_volume")`.
