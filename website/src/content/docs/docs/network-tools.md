---
title: Network Inspector & Packet Monitor
description: Inspect AppleTalk zones, NBP entities, routing tables, AEP pings, live packets, and the macOS Helper daemon.
---

AfterTalk includes built-in AppleTalk diagnostic tools modeled on classic Mac utilities like [InterPoll](https://macintoshgarden.org/apps/apple-inter-poll). Use them to verify cables and routers, see every service advertised on your network, test round-trip latency, and decode live AppleTalk packets.

## Open the diagnostic tools

- **macOS menu bar:** Choose **Network → Network Inspector…**, **Network → Packet Monitor…**, or **Network → Helper Monitor…**.
- **Toolbar:** Click **Utilities** and choose **Network Inspector…**, **Packet Monitor…**, or **Helper Monitor…**.
- **Settings:** Click **Tools…** in **Settings → Network**.

Network Inspector and Packet Monitor share a single **AppleTalk Tools** window with a transport selector at the top (**EtherTalk**, **LocalTalk over UDP**, or **AURP**).

## Network Inspector

The **Zones & NBP** tab scans your network for AppleTalk zones and queries every registered entity (`=:=`), including file servers (`AFPServer`), printers (`LaserWriter`, `ImageWriter`), workstations, `PPCToolBox` hosts, `Timbuktu Host` machines, and AppleTalk LAN games. Filter the list by zone, entity type, or text, and click a node to run an AppleTalk Echo Protocol (AEP) test.

![Network Inspector in AfterTalk showing AppleTalk zones, NBP entities, and an AEP echo test](/AfterTalk/gui/light/network-inspector.png)
![Network Inspector in AfterTalk showing AppleTalk zones, NBP entities, and an AEP echo test](/AfterTalk/gui/dark/network-inspector.png)

*Zones & NBP browser and AEP echo test in AppleTalk Tools*

The remaining tabs inspect lower-level state:

- **Routing Table:** Live view of RTMP routes and ZIP zone mappings when [AppleTalk Router](/AfterTalk/docs/routing/) is running.
- **MacIP Leases:** Active IPv4 leases assigned by [MacIP](/AfterTalk/docs/macip/).
- **Resolve:** Look up an NBP name or AppleTalk address (`net.node.socket`) and resolve its Ethernet MAC address via AARP.
- **Ping:** Send AEP echo requests to an NBP name or AppleTalk address and measure packet loss and round-trip time.

## Packet Monitor

Open the **Packet Monitor** tab (or choose **Packet Monitor…** directly) to capture and decode live AppleTalk frames on EtherTalk, LocalTalk over UDP, TashTalk, or AURP.

Packet Monitor decodes **AARP**, **DDP**, **RTMP**, **ZIP**, **NBP**, **ATP**, **ASP**, **AFP**, **PAP**, **AEP**, and **ADSP**. Filter by protocol to isolate specific traffic, and select any captured frame to inspect its decoded fields alongside a hex and ASCII dump.

![Packet Monitor in AfterTalk decoding live AppleTalk frames with a hex and ASCII dump](/AfterTalk/gui/light/packet-monitor.png)
![Packet Monitor in AfterTalk decoding live AppleTalk frames with a hex and ASCII dump](/AfterTalk/gui/dark/packet-monitor.png)

*Live AppleTalk packet dissector in AppleTalk Tools*

## Helper Monitor (macOS)

On macOS, **Helper Monitor** connects to the background `AfterTalkHelper` daemon over XPC. Use it when troubleshooting physical Ethernet permissions or Finder mounts:

- **Connections:** Shows active helper clients and open network sessions by protocol.
- **Log:** Streams live diagnostic messages from the helper daemon.

If Helper Monitor reports **Not Connected**, click **Enable Helper** (or **Finder Settings…**) to register and approve it in System Settings.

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

To check TCP/IP discovery protocols as well, run `aft talk discover --slp` (for Mac OS 8.5–9 Network Browser) or `aft talk discover --bonjour` (for Mac OS X).
