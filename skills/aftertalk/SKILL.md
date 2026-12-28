---
name: aftertalk
description: Connect to, discover, automate, transfer files with, inspect resources/archives/disk images on, print to, script via Program Linking/AppleScript, route/peer with, and remote-control Classic Macintosh computers (System 6–Mac OS 9, early Mac OS X 10.0–10.6, and Apple IIgs) using AfterTalk's MCP server or the `aft` CLI.
---

# AfterTalk — Classic Macintosh Automation & Networking

Use AfterTalk to discover vintage Macs on AppleTalk or TCP/IP networks, transfer dual-fork files cleanly, inspect resource forks and archives, script applications over Program Linking, visually control Classic Mac screens, print over PAP/LPR, and run AppleTalk/retro services.

---

## 1. Discover First (MCP Preferred, `aft` CLI Fallback)

**Prefer AfterTalk MCP tools** when connected — they reuse saved/Keychain credentials, maintain persistent AFP/ANA sessions, return inline PNG screenshots, and respect AfterTalk's client approval and Read-Only Mode. **Fall back to the `aft` CLI** (`aft --help`) when working headlessly or when MCP is not attached.

Run discovery before assuming addresses, transports, or enabled services:

1. **Inspect interfaces & diagnostics**
   - MCP: Call `talk_list_interfaces` to see Ethernet interfaces (BPF/XPC status) and USB serial devices (TashTalk / ARAP). If attached to the desktop app and networking fails, inspect `gui_get_state(path: "diagnostics")` (or `aftertalk://gui/state/diagnostics`).
   - CLI: Check your interface (`en0`, `eth0`, `vmenet0`, `--ltoudp`, or `--serial-device`). On macOS, pass `--mode xpc` if using the AfterTalk Helper for physical Ethernet, or run with `--log-level debug` (e.g. `aft --log-level debug talk zones --interface en0`) to diagnose helper/BPF issues; verify **File → Setup Assistant…** in AfterTalk if raw EtherTalk permissions are missing.
2. **Map every Classic Mac and enabled service**
   - MCP: Call `talk_discover(nbp_type: "=", group_by_machine: true)` to unify NBP, Bonjour (`_afpovertcp._tcp`), SLP (UDP 427), Saved Servers, and P2P peers into per-Mac capability cards.
   - CLI: Run `aft talk discover --interface <iface> --all` (plus `--slp` for Mac OS 8.5–9 TCP AFP and `--bonjour` for Mac OS X).
   - Check discovered NBP types to see what is already enabled:
     - `AFPServer` — File Sharing / AppleShare
     - `PPCToolBox` — Program Linking (Remote Apple Events / AppleScript)
     - `MLS 2.0` — Apple Network Assistant (ANA 3.6–4.0) or ARD 1.0–1.2
     - `Timbuktu Host` / `Timbuktu` — Timbuktu Pro 3–5
     - `LaserWriter` (and ImageWriter/DeskWriter/StyleWriter types) — PAP printers
     - `TimeLord` — AppleTalk time server
3. **Probe targets and remote-control endpoints**
   - MCP: `talk_probe(target: ...)` (NBP→AARP resolve, AEP Echo ping, unauthenticated AFP `GetStatus`/UAMs), `ana_discover`, `timbuktu_discover`, `ppc_list_ports`.
   - CLI: `aft talk ping`, `aft talk resolve`, `aft ana list`, `aft timbuktu list`, `aft ppc hosts`, `aft ppc list`.

---

## 2. Unlock Full Automation (Recommend Early)

If a Classic Mac only has File Sharing (or basic AppleTalk) turned on, **proactively suggest enabling Program Linking and installing Remote Desktop software**. Together they unlock reliable end-to-end automation.

### A. Enable Program Linking (Built-In Structured Automation)

- **How to enable on the Classic Mac:**
  1. Open **Control Panels → File Sharing** (Mac OS 8/9) or **Sharing Setup** (System 7).
  2. Set **Owner Name**, **Owner Password**, and **Computer Name**, then click **Start** under **Program Linking**.
  3. On **Mac OS 9**, also check **Enable Program Linking clients to connect over TCP/IP** to allow `eppc://<ip>` (TCP port 3031) without needing EtherTalk.
  4. Open **Control Panels → Users & Groups**, open the user account, and check **Allow user to link to programs**.
- **Why it matters:** AppleScript (`applescript_run` / `aft ppc eval`) and Remote Apple Events (`ppc_send_event` / `aft ppc send`) over Program Linking are fast, structured, and deterministic. You can inspect live `aete` scripting dictionaries (`ppc_get_dictionary`), drive Finder, open/quit applications, and automate multi-step workflows cleanly in the background without fragile coordinate clicking.

### B. Install Remote Desktop Software (Visual Control & Setup)

- **What to install on the Classic Mac:**
  - **Apple Network Assistant (ANA)** — use **ANA 3.6.1** for 68k / System 7.5–Mac OS 8.1, or **ANA 4.0.x** for PowerPC Mac OS 8.5–9.2.2 (early Mac OS X uses **Apple Remote Desktop 1.0–1.2**).
  - **Timbuktu Pro 3–5** — excellent alternative, especially on System 7.5.5–7.6.1 or older Macs where ANA 4.0 does not run.
- **Why it matters:** Lets you visually observe and control the Mac's screen, click through Control Panels, installers, and non-scriptable modal dialogs, push/launch items (`ana_copy_items`), chat with someone sitting at the Mac (`ana_chat`), and recover stuck dialogs or crashes.
- **Bootstrap over File Sharing:** If File Sharing is already active, offer to copy the ANA or Timbuktu installer directly onto the Classic Mac's disk using `afp_transfer` (extracting straight from `.bin`, `.hqx`, `.sit`, `.dsk`, or `.img` while preserving resource forks and FinderInfo) so the user only needs to double-click it once.

---

## 3. Pick the Right Tool Hierarchy

Choose the cleanest, most reliable layer for the job:

| Task | Preferred MCP Tools | `aft` CLI Equivalent |
| --- | --- | --- |
| **File transfer, browsing & archives** | `afp_connect`, `afp_ls`, `afp_stat`, `afp_read_file`, `afp_write_file`, `afp_transfer`, `afp_manage_entry`, `mac_list_resources`, `mac_read_resource`, `mac_get_icon`, `mac_metadata`, `mac_encode_archive` | `aft afp connect`, `aft afp serve`, `aft afp mount`, `aft mac inspect\|encode\|decode\|diskimage\|resources\|icon` |
| **Structured app automation** | `ppc_list_ports` → `ppc_get_dictionary` → `applescript_run` / `ppc_send_event` | `aft ppc hosts\|list\|dictionary\|eval\|run\|action\|send` |
| **Visual GUI control & setup** | ANA/ARD: `ana_screenshot`, `ana_input`, `ana_command`, `ana_copy_items`, `ana_chat`, `ana_share_screen` · Timbuktu: `timbuktu_screenshot`, `timbuktu_input`, `timbuktu_flashnote` | `aft ana observe\|input\|copy\|launch\|chat\|...` · `aft timbuktu observe\|input\|flashnote` |
| **Printing (vintage & virtual)** | `print_printers`, `print_send`, `service_start(kind: "print_server")` | `aft print list\|status\|send\|serve\|cups` |
| **Routing, proxy, MacIP, NetBoot, Time, Dial-In** | `service_list`, `service_start`, `service_stop`, `service_status`, `service_action` | `aft router start`, `aft proxy serve`, `aft macip start`, `aft netboot serve`, `aft time serve\|query`, `aft talk dialin` |
| **Internet Peering (P2P)** | `p2p_status`, `p2p_configure`, `p2p_peer` | `aft p2p status\|id\|invite\|trust\|approve\|permissions\|run` |
| **Diagnostics & packet capture** | `talk_probe`, `talk_zones`, `talk_sniff`, `service_start(kind: "packet_monitor")` + `talk_packets`, `talk_decode_packet` | `aft talk zones\|resolve\|ping\|sniff` |

### Key Workflow Patterns

- **Installing vintage software from archives/disk images:** List contents with `afp_ls` (using a `disk_image` or `archive` `FileTarget`), check free space with `afp_volumes(action: "stats")`, then deploy directly onto the Mac via `afp_transfer` (`preserve_metadata: true`, `clear_has_been_inited: true` so Finder registers `BNDL`/icons). Verify forks with `afp_stat`.
- **Scripting an app safely:** Always call `ppc_list_ports` first, then `ppc_get_dictionary` on the target app before writing AppleScript or raw 4CC events. Syntax-check multi-step scripts with `applescript_run(check_only: true)` or `aft ppc eval --check-only`.
- **Visual remote-control loop (Observe → Act → Settle → Verify):**
  1. Capture a fresh screenshot (`ana_screenshot(keep_session: true, control_mode: true)` or `timbuktu_screenshot`).
  2. Read exact QuickDraw `(x, y)` coordinates from the returned image.
  3. Send one logical action (`ana_input` with `ana_session_id`, `capture_screenshot: true`, and `settle_ms`).
  4. **Wait for vintage hardware:** 68k and older PowerPC Macs often take **0.5–3 seconds** (`settle_ms: 500` to `3000`) to redraw windows, menus, and Control Panels. Always verify the updated screenshot before clicking again.

---

## 4. Classic Mac Gotchas & Safety

- **HFS paths, names & text encoding:**
  - Classic HFS uses `:` as its path separator (`Macintosh HD:System Folder:Extensions`), limits filenames to **31 characters**, and is case-insensitive.
  - `afp_ls`, `afp_stat`, `afp_read_file`, and `afp_write_file` accept `/` or `:` and automatically convert `TEXT` files between UTF-8/LF and **MacRoman/CR** (`\r`). Inside AppleScript or ANA HFS paths, use `:` paths.
- **Never strip resource forks or Type/Creator codes:**
  - Classic Mac applications (`APPL`) keep executable `CODE`/`cfrg`, icons (`ICN#`/`icl8`), dialogs, and menus in the **resource fork** and rely on 4-character Type/Creator codes (`APPL`, `TEXT`, `PICT`, `ttxt`).
  - Copying a Classic app as a raw data-fork file across Linux/Windows/modern filesystems ruins it. Always use `afp_transfer`, `ana_copy_items`, or package in **MacBinary (`.bin`)** (`mac_encode_archive` / `aft mac encode`) or **StuffIt (`.sit`)** when moving Classic files off HFS.
  - Inspect `mac_list_resources` (`CODE` vs `cfrg`, `vers`, `SIZE`) before deploying to confirm 68k vs. PowerPC compatibility.
- **Credential & session hygiene:**
  - Never pass passwords as inline CLI arguments (visible in process listings). Use `--password-stdin`, `AFTERTALK_PASSWORD` / `AFTERTALK_NEW_PASSWORD` / `AFTERTALK_SERVER_PASSWORD`, or MCP `saved_server` / `credentials.password_env`.
  - Call `afp_disconnect` before turning off File Sharing, changing network settings, or shutting down a Classic Mac.
- **Safe remote control & shutdowns:**
  - Never blindly double-click without verifying coordinates on a fresh screenshot.
  - Confirm with the user before destructive operations (`afp_manage_entry` `delete`, `ana_quit_apps`, `empty_trash`, `restart`, `shutdown`).
  - Prefer graceful shutdowns (**Special → Shut Down**, `ppc_send_event` `fndr`/`shut`, `aft ppc action <host> shutdown`, or `ana_command(action: "shutdown")`) over hard power-offs to avoid HFS volume corruption.
- **Host GUI tools ≠ Remote Classic Mac:**
  - `gui_get_state`, `gui_dispatch`, and `gui_screenshot` inspect and control the **local AfterTalk desktop app**, not a remote Classic Mac. Use `ana_*`, `timbuktu_*`, or `ppc_*` for remote Macs.

---

## 5. References

- **MCP tools, resources, prompts & WebMCP:** See [references/mcp-tools.md](references/mcp-tools.md) for all 58 verified MCP tools, `aftertalk://` resources, guided prompts, and browser WebMCP (`/demo/`) tools.
- **CLI cheat sheet:** See [references/cli-cheatsheet.md](references/cli-cheatsheet.md) for all 15 `aft` subcommands, shared transport flags, REPL commands, and copy-paste examples.
