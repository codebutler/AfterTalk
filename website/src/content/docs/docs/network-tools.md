---
title: AppleTalk Tools
description: Inspect zones, NBP entities, routing tables, AEP pings, live packets, and the macOS AfterTalk Helper daemon with InterPoll-style diagnostic tools.
---

AfterTalk includes built-in AppleTalk diagnostic tools modeled on classic Mac utilities like [InterPoll](https://macintoshgarden.org/apps/apple-inter-poll). Use them to verify cables and routers, see every service advertised on your network, test round-trip latency, and decode live AppleTalk packets. For the interactive topology view, drag-and-drop transfers, and live packet pulses, see [Network Map](/AfterTalk/docs/network-map/); for the classic two-column browser and unified Remote Computer Get Info (`⌘I`), see [Chooser](/AfterTalk/docs/chooser/).

## Open AppleTalk Tools

- **macOS menu bar:** Choose **Network → Network Inspector…**, **Network → Packet Monitor…**, or **Network → Helper Monitor…**.
- **Toolbar:** Click **Utilities** and choose **Network Inspector…**, **Packet Monitor…**, or **Helper Monitor…**.
- **Settings:** Click **Tools…** in **Settings → Network**.

Network Inspector and Packet Monitor share a single **AppleTalk Tools** window with a transport selector at the top (**EtherTalk**, **LocalTalk over UDP**, or **AURP**). The Web Demo leaves out **LocalTalk over UDP**, which browsers can’t open.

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

For multi-protocol per-host probing (**Identity & Network**, **Services & Capabilities**, and **System & Software**) directly from the main window, press **`⌘I`** on any node in the [Network Map](/AfterTalk/docs/network-map/) or [Chooser](/AfterTalk/docs/chooser/#remote-computer-get-info-i), or run `aft talk info` below.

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

# Discover active AppleTalk LAN game lobbies and measure live AEP RTT/jitter
aft talk discover --interface en0 --games --ping

# Resolve an NBP name or AppleTalk address to its AARP MAC address
aft talk resolve --interface en0 Mac9

# Send AppleTalk Echo Protocol (AEP) pings
aft talk ping --interface en0 Mac9 --count 4 --size 32

# Run unified multi-protocol Remote Computer Get Info (add --deep or --json)
aft talk info --interface en0 "Quadra 800"

# Live AppleTalk packet dissector with protocol filter and hex/ASCII dump
aft talk sniff --interface en0 --filter nbp,asp,zip --hex
```

To check TCP/IP discovery protocols as well, run `aft talk discover --slp` (for Mac OS 8.5–9 Network Browser) or `aft talk discover --bonjour` (for Mac OS X). See [`aft talk`](/AfterTalk/docs/cli/#aft-talk--appletalk-diagnostics--dial-in) in the [CLI reference](/AfterTalk/docs/cli/) for all discovery, ping, resolve, and packet-sniffer flags. For common connection problems, see [Troubleshooting](/AfterTalk/docs/troubleshooting/).
