---
title: Network Map & AppleTalk Tools
description: Explore your AppleTalk topology in the live Network Map and inspect zones, NBP entities, routing tables, AEP pings, live packets, and the macOS AfterTalk Helper daemon.
---

AfterTalk combines a live **Network Map** in its main window with built-in AppleTalk diagnostic tools modeled on classic Mac utilities like [InterPoll](https://macintoshgarden.org/apps/apple-inter-poll). Use them to visualize every fabric and vintage Mac on your network, verify cables and routers, test round-trip latency, and decode live AppleTalk packets.

## Network Map

The **Network Map** is AfterTalk’s default main window view (**⌘1**, or click the **Map** button in the top-right toolbar switcher). It draws a live 3-level orthogonal topology across every active fabric:

1. **Local hub:** Your computer running AfterTalk, showing active hosted service icons.
2. **Active gateways:** Local LAN interfaces (**EtherTalk**, **LocalTalk**, **TCP/IP**), connected [Internet Peering](/AfterTalk/docs/peers/) peers, active RTMP/AURP [routers](/AfterTalk/docs/routing/), and [ARAP/PPP dial-in](/AfterTalk/docs/dial-in/) gateways.
3. **Discovered devices:** Vintage Macs, file servers, and printers with era-accurate Classic Mac icons (System 6, System 7, Mac OS 8/9) and distinct **LaserWriter** vs. **ImageWriter** icons.

![Live 3-level orthogonal Network Map in AfterTalk showing EtherTalk, LocalTalk, and Internet Peering branches with classic Mac and printer icons](/AfterTalk/gui/light/network-map.png)
![Live 3-level orthogonal Network Map in AfterTalk showing EtherTalk, LocalTalk, and Internet Peering branches with classic Mac and printer icons](/AfterTalk/gui/dark/network-map.png)

*Live 3-level orthogonal Network Map in AfterTalk*

### Layout, zoom & navigation

- **Orientations:** Switch between **Top-Down** and **Left-to-Right** layouts using the bottom-left layout buttons or **View → Network Map Layout**.
- **Zoom & pan:** Use the bottom-left **Zoom Out (`-`)**, **Fit to Window (`0`)**, and **Zoom In (`+`)** controls, trackpad pinch-to-zoom, or **⌘/Ctrl + scroll**. Drag empty canvas space or two-finger scroll to pan, double-click empty canvas space to fit the map to the window, and use the Platinum scrollbars that appear automatically when zoomed beyond the window bounds.
- **Clickable mini service icons:** Each multi-service node card shows 14×14 service icons (file sharing, printing, remote control, Program Linking, and hosted services). Click any mini icon to jump straight to that service’s primary action.
- **Capability-aware context menu:** Right-click any node (or press **Shift+F10** / **Menu**) for actions tailored to that device — including **Browse Files (AFP)**, **Remote Control**, **Pull Clipboard from Mac**, **Push Clipboard to Mac**, **Type Clipboard as Keystrokes**, **Print Document…**, **Ping (AEP Echo)…**, **Show in Packet Monitor**, and **Get Info**.
- **Get Info inspector:** Double-click any node or press **⌘I** to open a Platinum **Info** modal displaying network addresses, zone, transport, hop distance, OS/machine details, AFP versions/UAMs, a **Services & Capabilities** table, and an **Actions** menu with full context-menu parity.
- **Keyboard navigation:** Move spatially across the map with **↑ / ↓ / ← / →**, cycle through nodes and clickable mini service icons with **Tab / Shift+Tab**, open the primary action with **Enter / ⌘O** (or **Space** on a focused mini service icon), open **Get Info** with **⌘I**, rescan with **⌘R**, and clear focus with **Escape**.

## Open AppleTalk Tools

- **macOS menu bar:** Choose **Network → Network Inspector…**, **Network → Packet Monitor…**, or **Network → Helper Monitor…**.
- **Toolbar:** Click **Utilities** and choose **Network Inspector…**, **Packet Monitor…**, or **Helper Monitor…**.
- **Settings:** Click **Tools…** in **Settings → Network**.

Network Inspector and Packet Monitor share a single **AppleTalk Tools** window with a transport selector at the top (**EtherTalk**, **LocalTalk over UDP**, or **AURP**).

## Network Inspector

The **Zones & NBP** tab scans your network for AppleTalk zones and queries every registered entity (`=:=`), including file servers (`AFPServer`), printers (`LaserWriter`, `ImageWriter`, `ImageWriter II`, `LQ` — each rendered with its distinct Classic Mac icon), workstations, `PPCToolBox` hosts, `Timbuktu Host` machines, and AppleTalk LAN games. Filter the list by zone, entity type, or text, and click a node to run an AppleTalk Echo Protocol (AEP) test.

![Network Inspector in AfterTalk showing AppleTalk zones, NBP entities, and an AEP echo test](/AfterTalk/gui/light/network-inspector.png)
![Network Inspector in AfterTalk showing AppleTalk zones, NBP entities, and an AEP echo test](/AfterTalk/gui/dark/network-inspector.png)

*Zones & NBP browser and AEP echo test in AppleTalk Tools*

The remaining tabs inspect lower-level state:

- **Routing Table:** Live view of RTMP routes and ZIP zone mappings when [AppleTalk Router](/AfterTalk/docs/routing/) is running.
- **MacIP Leases:** Active IPv4 leases assigned by [MacIP](/AfterTalk/docs/dial-in/#macip).
- **Resolve:** Look up an NBP name or AppleTalk address (`net.node.socket`) and resolve its Ethernet MAC address via AARP.
- **Ping:** Send AEP echo requests to an NBP name or AppleTalk address and measure packet loss and round-trip time.

## Packet Monitor

Open the **Packet Monitor** tab (or choose **Packet Monitor…** directly) to capture and decode live AppleTalk frames on EtherTalk, LocalTalk over UDP, TashTalk, or AURP.

Packet Monitor decodes **AARP**, **DDP**, **RTMP**, **ZIP**, **NBP**, **ATP**, **ASP**, **AFP**, **PAP**, **AEP**, and **ADSP**. Filter by protocol to isolate specific traffic, and select any captured frame to inspect its decoded fields alongside a hex and ASCII dump.

![Packet Monitor in AfterTalk decoding live AppleTalk frames with a hex and ASCII dump](/AfterTalk/gui/light/packet-monitor.png)
![Packet Monitor in AfterTalk decoding live AppleTalk frames with a hex and ASCII dump](/AfterTalk/gui/dark/packet-monitor.png)

*Live AppleTalk packet dissector in AppleTalk Tools*

## AfterTalk Helper Monitor (macOS)

On macOS, **Helper Monitor** connects over XPC to the background `AfterTalkHelper` daemon (polling every 2 seconds while open) to diagnose physical Ethernet (`/dev/bpf`) access and Finder FSKit sessions:

- **Status bar:** Displays `AfterTalk Helper: Connected` with active client and session counts, or `AfterTalk Helper: Not Connected` with an **Enable Helper** / **Finder Settings…** button to register and approve the daemon in System Settings.
- **Connections tab:** Lists every active session proxied through the helper (**Protocol** — `TCP/IP` or `AppleTalk` — **Server**, **Started**, and **Session** ID).
- **Log tab:** Streams the last 500 timestamped helper log entries with **Copy Log** and **Clear Log** buttons.

![Helper Monitor window in AfterTalk showing a connected AfterTalk Helper daemon with active TCP/IP and AppleTalk sessions](/AfterTalk/gui/light/helper-monitor.png)
![Helper Monitor window in AfterTalk showing a connected AfterTalk Helper daemon with active TCP/IP and AppleTalk sessions](/AfterTalk/gui/dark/helper-monitor.png)

*Helper Monitor displaying active sessions in AfterTalk Helper*

## Diagnostics from Terminal

Every diagnostic view has a matching `aft talk` command. Replace `en0` with your Ethernet interface, or swap `--interface en0` for `--ltoudp`, `--serial-device /dev/cu.usbserial-...`, or `--aurp host`:

```bash
# List AppleTalk zones
aft talk zones --interface en0

# Discover all NBP entities across all zones (add --watch for live updates)
aft talk discover --interface en0 --all

# Resolve an NBP name or AppleTalk address to its AARP MAC address
aft talk resolve --interface en0 Mac9

# Send AppleTalk Echo Protocol (AEP) pings
aft talk ping --interface en0 Mac9 --count 4 --size 32

# Live AppleTalk packet dissector with protocol filter and hex/ASCII dump
aft talk sniff --interface en0 --filter nbp,asp,zip --hex
```

To check TCP/IP discovery protocols as well, run `aft talk discover --slp` (for Mac OS 8.5–9 Network Browser) or `aft talk discover --bonjour` (for Mac OS X). See [`aft talk`](/AfterTalk/docs/cli/#aft-talk--appletalk-diagnostics--dial-in) in the [CLI reference](/AfterTalk/docs/cli/) for all discovery, ping, resolve, and packet-sniffer flags. For common connection problems, see [Troubleshooting](/AfterTalk/docs/troubleshooting/).
