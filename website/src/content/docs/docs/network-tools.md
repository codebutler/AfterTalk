---
title: AppleTalk Tools
description: Inspect AppleTalk zones, NBP entities, routing tables, AEP pings, live packets, and the macOS AfterTalk Helper daemon.
---

AfterTalk includes built-in AppleTalk diagnostic tools modeled on classic Mac utilities like [InterPoll](https://macintoshgarden.org/apps/apple-inter-poll), alongside a live interactive **Network Map** in the main AfterTalk window. Use them to visualize every fabric and vintage Mac on your network, verify cables and routers, see every service advertised on your network, drop files straight onto vintage Macs and printers, test round-trip latency, and decode live AppleTalk packets.

## Live Network Map, Vintage Hardware Icons & Drag-and-Drop

Switch between **Map** (`⌘1`) and **Chooser** (`⌘2`) in the main AfterTalk window to view a live 3-level orthogonal topology across EtherTalk, LocalTalk, TCP/IP, MacIP, P2P WebRTC peers, RTMP/AURP routers, and ARAP Dial-In clients.

### Automatic Vintage Hardware Icons

AfterTalk automatically matches discovered Macs and printers to 32×32 Classic Mac Platinum hardware silhouettes (**Compact Mac**, **LC Pizza Box**, **Desktop Mac**, **Beige Tower**, **All-in-One Performa**, **PowerBook**, **iMac G3**, **iBook**, **G3/G4/G5 Tower**, **Mac mini G4**, **Apple IIgs**, **LaserWriter**, **ImageWriter**, and **StyleWriter / DeskWriter**):

- **Bonjour `_device-info._tcp` (zero auth):** Passively reads `model=...` TXT records (`PowerMac3,6`, `PowerMac10,1`, `PowerBook6,5`, `iMac`, `Xserve`).
- **Apple `Gestalt('mach')` & model heuristics:** Maps Apple machine IDs (e.g., LC II, Quadra 840AV, PowerBook 540c) and classic model names/hostnames to the matching chassis.
- **Printers (zero auth via NBP & PAP):** Distinguishes **ImageWriter II / LQ**, **StyleWriter / DeskWriter**, and **LaserWriter** from NBP types and PAP `product` queries.
- **OS-era fallback & manual picker:** Stock Classic Macs fall back to OS-era icons (System 6, System 7, Mac OS 8, Mac OS 9). Press `⌘I` (or double-click a node) to open **Get Info**, then click its 32×32 icon to pick any vintage silhouette or reset to **Automatic**.

![Live Network Map in AfterTalk showing vintage Mac and printer hardware icons across EtherTalk, LocalTalk, and P2P](/AfterTalk/gui/light/network-map.png)
![Live Network Map in AfterTalk showing vintage Mac and printer hardware icons across EtherTalk, LocalTalk, and P2P](/AfterTalk/gui/dark/network-map.png)

*Live Network Map in AfterTalk with automatic vintage Mac and printer hardware icons*

### Drag-and-Drop onto Network Map Nodes

You can drag files and folders from your OS (macOS Finder, Linux file manager, or browser) — or drag items directly out of an open AFP File Browser or Disk Image Browser window — onto any capable Network Map node:

- **Mac / File Server nodes (`AFP` / `ANA` / `Timbuktu`):** Uploads dropped files and folders (preserving Classic Mac resource forks and Finder metadata) into an open AFP volume, prompts to select a destination volume if multiple are open or when connecting, or opens **Copy Items** when only Apple Network Assistant is available.
- **Printer nodes (`LaserWriter`, `ImageWriter`, `DeskWriter`, `Color StyleWriter`):** Dropping a PDF, PostScript, image, or text file opens the Print dialog pre-targeted to that printer.
- **Center AfterTalk Hub node:** Dropping a Classic Mac disk image (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.image`) opens it in the Disk Image Browser (or offers read-only AppleShare sharing when File Sharing is running); dropping a classic archive (`.sit`, `.hqx`, `.bin`) opens the Archive Inspector; dropping regular files or folders copies them into your local shared AppleShare folder when File Sharing is active.
- **Non-droppable nodes:** Pure routers, local transport ports, and gateways never highlight as drop targets.

![Network Map in AfterTalk highlighting Quadra 800 with a Platinum focus halo and Upload to Quadra 800 placard during drag-and-drop](/AfterTalk/gui/light/network-map-drop.png)
![Network Map in AfterTalk highlighting Quadra 800 with a Platinum focus halo and Upload to Quadra 800 placard during drag-and-drop](/AfterTalk/gui/dark/network-map-drop.png)

*Dragging files directly onto a Classic Mac node on the live Network Map*

## Open AppleTalk Tools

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
