---
title: MCP & AI assistants
description: Connect Claude Code, Claude Desktop, Codex, Cursor, VS Code, or any Model Context Protocol (MCP) assistant to AfterTalk.
---

AfterTalk exposes a [Model Context Protocol (MCP)](https://modelcontextprotocol.io) server with **64 native tools across 6 profiles**, **16 `aftertalk://` resources and URI templates**, and **7 guided prompts** so AI assistants can discover vintage Macs, browse and transfer files, inspect resource forks and decode Classic Mac media (MacPaint, HyperCard, PICT), run LaserWriter Utility diagnostics, sync clipboards, manage host services (including live disk image AFP volumes, Time Machine targets, and Phase 1/2 routing), control remote screens, run AppleScript, and inspect or drive the local AfterTalk desktop app — with per-client approval and optional Read-Only Mode.

## Connect through the desktop app

1. Open **Settings → MCP**, choose whether to enable **Read-Only Mode**, and click **Start** if the server is off.
2. Configure your assistant using one of the setups below — or click **Agent Instructions…** in **Settings → MCP** to copy pre-filled snippets with your exact `aft` executable path.
3. Restart or reload your assistant. The first time it connects, select it in AfterTalk’s **Clients** list and click **Approve**.
4. Click **Activity…** to audit every tool call, or select a client and click **Revoke** to withdraw access.

To require the desktop app’s approval and access policies (failing instead of falling back to standalone mode when the app is closed), add `"--require-gui"` to the `args` array (for example `["mcp", "--require-gui"]`).

![MCP settings in AfterTalk showing the running server, local HTTP endpoint, and approved and pending AI clients](/AfterTalk/gui/light/mcp.png)
![MCP settings in AfterTalk showing the running server, local HTTP endpoint, and approved and pending AI clients](/AfterTalk/gui/dark/mcp.png)

*MCP settings and client approval in AfterTalk*

![Agent Setup Instructions window in AfterTalk showing syntax-highlighted MCP JSON configuration, stdio command, and local HTTP URL](/AfterTalk/gui/light/mcp-agent-instructions.png)
![Agent Setup Instructions window in AfterTalk showing syntax-highlighted MCP JSON configuration, stdio command, and local HTTP URL](/AfterTalk/gui/dark/mcp-agent-instructions.png)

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
claude mcp add aftertalk -- aft mcp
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

## Available tools, profiles & resources

Pass `--profile <all|core|services|p2p|mounts|remote|gui>` to restrict which tool groups are exposed (defaults to `all`). Adding `--read-only` disables all mutating operations across every profile.

### Tool profiles (64 native tools)

| Profile | Tools | Capabilities |
| --- | --- | --- |
| **`core`** *(28)* | `talk_list_interfaces`, `talk_zones`, `talk_discover`, `talk_probe`, `time_query`, `talk_sniff`, `talk_packets`, `talk_decode_packet`, `app_update_check`; `afp_connect`, `afp_change_password`, `afp_disconnect`, `afp_volumes`, `afp_ls`, `afp_stat`, `afp_read_file`, `afp_write_file`, `afp_transfer`, `afp_manage_entry`; `mac_metadata`, `mac_list_resources`, `mac_read_resource`, `mac_get_icon`, `mac_encode_archive`, `mac_decode_media`; `print_printers`, `print_send`, `print_utility` | AppleTalk/SLP/Bonjour discovery, AEP ping, AARP resolve, live packet capture/dissection, AFP file transfer (plus `disk_image` and `archive` targets), resource forks & icons, lossless `maczip`/`macbinary`/`binhex` encoding, **MacPaint (`PNTG`) / HyperCard (`STAK`) / `PICT` decoding** (`mac_decode_media` returns structured cards/scripts + inline PNG), printing (including 4-color `color` mode), and **LaserWriter Utility over PAP** (`print_utility`: `info`, `fonts`, `startup_page`, `rename`, `download_font`, `exec`). |
| **`services`** *(5)* | `service_list`, `service_start`, `service_stop`, `service_status`, `service_action` | Start, inspect, and control host services (`afp_server`, `print_server`, `lpr`, `router`, `macip`, `time_server`, `netboot`, `retro_proxy`, `arap`, `packet_monitor`, `adsp_bridge`). Supports **live read-only disk image AFP volumes** (`volumes` with `kind: "disk_image"` / `images` and `service_action` `add_volume`/`update_volume`), **Time Machine `_adisk._tcp`** & `quota_mb`, **Phase 1 ↔ Phase 2 transition routing** (`phase1_transition_routing`), and unified ARAP/PPP dial-in. |
| **`p2p`** *(3)* | `p2p_status`, `p2p_configure`, `p2p_peer` | Manage Internet Peering identity, visibility, invites, trust approvals, permissions, and per-folder ACLs. |
| **`mounts`** *(3)* | `mount_list`, `mount_volume`, `unmount_volume` | List, mount, and unmount vintage Mac volumes via macOS FSKit or Linux FUSE 3. |
| **`remote`** *(22)* | `ppc_list_ports`, `ppc_get_dictionary`, `ppc_send_event`, `ppc_clipboard_get`, `ppc_clipboard_set`, `applescript_run`; `ana_discover`, `ana_command`, `ana_screenshot`, `ana_input`, `ana_share_screen`, `ana_copy_items`, `ana_quit_apps`, `ana_announce_audio`, `ana_chat`; `timbuktu_discover`, `timbuktu_info`, `timbuktu_screenshot`, `timbuktu_input`, `timbuktu_flashnote`, `timbuktu_clipboard_get`, `timbuktu_clipboard_set` | Program Linking & AppleScript, **bidirectional Classic Mac clipboard sync** (`ppc_clipboard_*` and `timbuktu_clipboard_*` for text + `PICT`/PNG), and full ANA/ARD 1.x & Timbuktu Pro remote observation, input, screen projection, file push, chat, audio, and FlashNotes. |
| **`gui`** *(3)* | `gui_get_state`, `gui_dispatch`, `gui_screenshot` | Inspect and drive the local AfterTalk desktop app — including Network Map (`set_main_view`, `network_map.set_orientation`, `network_map.select_node`, `network_map.open_inspector`), Spacebar Quick Look (`quick_look`), LaserWriter Utility, and focused-window clipboard actions (`clipboard_pull`, `clipboard_push`, `clipboard_type`). |

### Resources & guided prompts

- **10 static `aftertalk://` resources:** `capabilities`, `interfaces`, `saved-servers`, `sessions`, `transfers`, `services`, `packets`, `network/topology`, `p2p/state`, and `gui/state`.
- **6 parameterized URI templates:** `sessions/{session_id}/messages`, `services/{service_id}/snapshot`, `packets/{packet_id}`, `gui/state/{+path}`, `afp/{session_id}/{volume}/{+path}`, and `diskimage/{encoded_path}/{+inner_path}`.
- **7 guided prompts:** `explore_appletalk_network`, `inspect_classic_mac_app`, `diagnose_appletalk_issue`, `install_vintage_software`, `bridge_local_macs_with_peer`, `script_classic_mac_app`, and `test_classic_mac_build`.
- **Browser WebMCP (`/demo/`):** The interactive WebAssembly demo also exposes a 20-tool subset (`navigator.modelContext`), including `ppc_list_ports`, `gui_state`, and `gui_action` (with Network Map, Quick Look, and LaserWriter Utility support).

## Agent Skill

Install AfterTalk’s official [Agent Skill](https://github.com/codebutler/AfterTalk/tree/main/skills/aftertalk) so your assistant knows Classic Mac workflows out of the box — including network discovery, preserving resource forks and Type/Creator codes, recommending [Program Linking](/AfterTalk/docs/linking/) and [Remote Control](/AfterTalk/docs/remote/) (Apple Network Assistant or Timbuktu Pro) for full automation, and falling back cleanly to the `aft` CLI:

```bash
npx skills add codebutler/AfterTalk
```

Works with Claude Code, Codex, Cursor, Gemini CLI, and any other [Agent Skills](https://agentskills.io)-compatible client.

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

Standalone mode communicates over standard input and output (or `--transport http`) outside the desktop app’s **Clients** list. See [`aft mcp`](/AfterTalk/docs/cli/#aft-mcp--model-context-protocol-server) for every profile, pacing, and HTTP flag.

## Real-hardware service & transport options

When managing services and transports through MCP tools (`talk_list_interfaces`, `service_start`, `service_action`, `service_status`):

- **TashTalk v2 Self-ID & hotplug:** Pass `probe_tashtalk: true` to `talk_list_interfaces` to probe USB serial bridges via Self-ID (`0x04`), omit `serial_device` (or pass `"auto"`) on `type: "tashtalk"` transports, and configure `tashtalk@auto:<net>:<zone>` plus optional `tashtalk_hotplug: false` on `router` services (whose `service_status` counters include `bogus_source_drops`).
- **Classic AFP server quirk guards (`afp_server`):** Configure `legacy_volume_cap` (`"none"`, `"2gb"`, or `"4gb"`, server-wide or per-volume), `fix_a_fork` / `auto_restore_type_creator` (boolean, server-wide or per-volume), `uam_policy` (`"uniform"`, `"strict-tcp"`, `"modern-tcp"`), `appletalk_uams` / `localtalk_uams` / `ethertalk_uams` / `tcp_uams`, `mac_encoding` (`"macroman"`, `"shift-jis"`), and `unicode_normalization` (`"nfc"`, `"nfd"`, `"preserve"`). Live per-volume `legacy_volume_cap` and `fix_a_fork` updates are also supported via `service_action(action: "update_volume")`.
