---
title: Network Map
description: Explore your live AppleTalk topology, watch real-time TX/RX LEDs and peer-to-peer packet pulses, drag files onto vintage Macs and printers, and monitor active LAN game lobbies.
---

The **Network Map** is AfterTalk’s default main window view (**⌘1**, or click the **Map** icon in the top-right segmented toggle). Directly beneath the unified 48×42 icon-only Platinum top toolbar, it draws a live, frameless recursive orthogonal topology across every active fabric:

1. **Local hub:** Your computer running AfterTalk, showing frameless icons for active hosted services (File Sharing, Print Server, Retro Proxy, Time Server, NetBoot, Router, MacIP, Dial-In, MCP).
2. **Active gateways & fabrics:** Local LAN ports (**EtherTalk**, **LocalTalk**, **TCP/IP**), connected [Internet Peering](/AfterTalk/docs/peers/) peers, active RTMP/AURP [routers](/AfterTalk/docs/routing/), and [ARAP/PPP dial-in](/AfterTalk/docs/dial-in/) gateways. Offline peers and empty inactive ports stay hidden automatically.
3. **Downstream routers, bridges & collapsible zones (4+ levels):** RTMP-discovered `nextIR` routers, hardware LocalTalk bridges (such as **Apple Internet Router**, **GatorBox**, or **Kinetics FastPath**), multi-zone **AURP / GlobalTalk** gateways, and multi-fabric P2P peers nest cleanly beneath the fabric port or gateway they are reached through.
4. **Discovered devices:** Vintage Macs, file servers, Apple IIgs systems, and AppleTalk printers hanging cleanly from their local fabric, downstream router, or zone group along colored fabric spines.

When no downstream routers, hardware bridges, or multi-zone gateways are present, the map stays in its clean, compact 3-level layout automatically.

![Live 3-level orthogonal Network Map in AfterTalk showing the unified 48x42 icon-only toolbar, EtherTalk, LocalTalk, and Internet Peering branches with vintage Mac and printer hardware icons](/AfterTalk/gui/light/network-map.png)
![Live 3-level orthogonal Network Map in AfterTalk showing the unified 48x42 icon-only toolbar, EtherTalk, LocalTalk, and Internet Peering branches with vintage Mac and printer hardware icons](/AfterTalk/gui/dark/network-map.png)

*AfterTalk’s unified 48×42 icon-only toolbar and live 3-level orthogonal Network Map*

## Unified 48×42 icon-only toolbar

The top strip of the main window uses 48×42 Platinum bevel buttons with crisp 32×32 icons:

- **Left:** **Connect to Server…** (**⌘K**) for direct TCP/IP or AppleTalk connections.
- **Center:** **Mounts** (mounted macOS FSKit / Linux FUSE volumes) followed by 1:1 service buttons for your pinned and running services. Running services display in full color with live count badges; stopped services show a classic 50% dithered icon and status dot. Click any service button for its overflowing dropdown menu, or right-click the strip to open **Customize Toolbar…**.
- **Right:** **Utilities** (Network Inspector, Packet Monitor, Helper Monitor, Program Linking, Script Editor, LaserWriter Utility) and the icon-only **Map | Chooser** segmented bevel toggle (**⌘1** / **⌘2**).
- **Compact mini toolbar mode:** Click the titlebar zoom box (or press **⌘0**) to collapse the main window into a compact toolbar-only strip using the exact same 48×42 buttons, and click again to restore your saved window size.

## Multi-hop routers, hardware bridges & collapsible zones

For routed AppleTalk campuses, hardware LocalTalk bridges, and multi-zone AURP / GlobalTalk gateways, the Network Map expands recursively to arbitrary depth in both **Top-Down** and **Left-to-Right** orientations:

- **Downstream RTMP routers & hardware bridges:** Routers learned via RTMP `nextIR` — including hardware LocalTalk-to-Ethernet bridges (**GatorBox**, **Kinetics FastPath**, **Apple Internet Router**, or LocalTalk-bridging Quadras) — attach directly beneath the local fabric port they were discovered on rather than directly to the root hub, nesting remote sub-routers, zones, and Macs underneath.
- **Classic Mac Platinum disclosure triangles:** Collapsible intermediate branch nodes (downstream routers, hardware bridges, multi-zone AURP/GlobalTalk gateways, zone groups, and multi-fabric P2P peers) display a Classic Mac OS 8/9 disclosure triangle on the left edge of the card. Click the triangle, press **Enter** / **Space** when focused, or choose **Expand / Collapse** from the right-click menu.
- **Compact collapsed summaries & smart defaults:** Collapsed branches display a clean comma-delimited summary line (such as `6 zones, 18 hosts` or `3 hosts`). Large multi-zone AURP / GlobalTalk gateways start collapsed by default so dozens of remote zones never crowd your local LAN, while simple single-fabric P2P peers remain in the flat 3-level view and multi-fabric P2P peers expand on demand to show each remote fabric.

![5-level recursive Network Map in AfterTalk showing EtherTalk, Core Router, Print Shop Router, and downstream Classic Macs alongside LocalTalk](/AfterTalk/gui/light/network-map-nlevel.png)
![5-level recursive Network Map in AfterTalk showing EtherTalk, Core Router, Print Shop Router, and downstream Classic Macs alongside LocalTalk](/AfterTalk/gui/dark/network-map-nlevel.png)

*Recursive 5-level campus topology with chained RTMP routers (`EtherTalk → Core Router → Print Shop Router → Devices`)*

![Network Map in AfterTalk showing a multi-zone GlobalTalk AURP gateway with selectively expanded 68kMLA and RetroLab zones and collapsed sibling zones](/AfterTalk/gui/light/network-map-globaltalk.png)
![Network Map in AfterTalk showing a multi-zone GlobalTalk AURP gateway with selectively expanded 68kMLA and RetroLab zones and collapsed sibling zones](/AfterTalk/gui/dark/network-map-globaltalk.png)

*Collapsible multi-zone AURP / GlobalTalk gateway with selectively expanded zones and compact sibling host counts*

## Topology wire styles, TX/RX LEDs & live packet pulses

Every edge on the Network Map is strictly orthogonal (90° horizontal and vertical segments with crisp 5×5 schematic junction dots at interior trunk splits and device tap points):

- **Hub-to-gateway wire styles:**
  - **Solid** lines connect your hub to local LAN ports (**EtherTalk**, **LocalTalk**, **TCP/IP**) and local routers.
  - **Dashed** lines indicate direct wide-area links: **Direct P2P** peers, remote **AURP** routers, and **ARAP Dial-In** gateways.
  - **Dotted** lines indicate **Relayed (TURN) P2P** connections.
- **Colored fabric spines:** Level-2 gateway to Level-3 device spines are always solid and color-coded by fabric.
- **7×7 transceiver TX/RX LEDs:** Active nodes and ports blink classic hardware-style LEDs — **green** on transmit (TX), **amber** on receive (RX), and neutral gray at rest — returning to **0% idle CPU** whenever traffic stops.
- **Live packet pulses across any depth (Hub, peer-to-peer & collapsed subtrees):** Real traffic animates sleek 5×5pt square packet pulses along the exact orthogonal wire path across any tree depth — climbing to the lowest common ancestor and descending for **Hub ↔ Node** and **direct `Node A → Node B`** flows. When an active host sits inside a collapsed router or zone subtree, pulses route cleanly to and from its nearest visible collapsed ancestor while preserving **0% idle CPU** whenever traffic stops.

![Network Map in AfterTalk showing glowing green TX and amber RX transceiver LEDs alongside live 6x6 blue packet pulses traveling along orthogonal wires](/AfterTalk/gui/light/network-map-activity.png)
![Network Map in AfterTalk showing glowing green TX and amber RX transceiver LEDs alongside live 6x6 blue packet pulses traveling along orthogonal wires](/AfterTalk/gui/dark/network-map-activity.png)

*Live 7×7 TX/RX transceiver LEDs and 6×6 packet pulses moving across the Network Map*

## Automatic vintage Mac & printer icons

AfterTalk automatically matches discovered Macs and printers to 32×32 Classic Mac Platinum hardware silhouettes (**Compact Mac**, **LC Pizza Box**, **Desktop Mac**, **Beige Tower**, **All-in-One Performa**, **PowerBook**, **iMac G3**, **iBook**, **G3/G4/G5 Tower**, **Mac mini G4**, **Apple IIgs**, **LaserWriter**, **ImageWriter**, and **StyleWriter / DeskWriter**):

- **Bonjour `_device-info._tcp` (zero auth):** Passively reads `model=...` TXT records (`PowerMac3,6`, `PowerMac10,1`, `PowerBook6,5`, `iMac`, `Xserve`).
- **Apple `Gestalt('mach')` & model heuristics:** Maps Apple machine IDs and classic model names/hostnames to the matching chassis.
- **Printers (zero auth via NBP & PAP):** Distinguishes **ImageWriter II / LQ**, **StyleWriter / DeskWriter**, and **LaserWriter** from NBP types and PAP `product` queries.
- **OS-era fallback & manual picker:** Unidentified Classic Macs fall back to era-accurate icons (System 6, System 7, Mac OS 8, Mac OS 9). Press **⌘I** (or double-click any node) to open **Get Info**, then click its 32×32 icon to pick any vintage silhouette or reset to **Automatic**.

![Choose Icon dialog in AfterTalk displaying vintage Mac and printer hardware silhouettes alongside Automatic detection](/AfterTalk/gui/light/choose-icon.png)
![Choose Icon dialog in AfterTalk displaying vintage Mac and printer hardware silhouettes alongside Automatic detection](/AfterTalk/gui/dark/choose-icon.png)

*Choosing a custom vintage hardware icon from Get Info*

## Drag-and-drop onto map nodes

Drag files or folders directly from your OS (macOS Finder, Linux file manager, or browser) — or drag selected items out of an open AFP File Browser or Disk Image Browser window — onto any capable Network Map node:

- **Mac / File Server nodes (`AFP` / `ANA` / `Timbuktu`):** Uploads dropped files and folders (preserving Classic Mac resource forks and Finder metadata) into an open AFP volume, prompts to pick a destination volume if multiple are open or when connecting, or opens **Copy Items** when only Apple Network Assistant is available.
- **Printer nodes (`LaserWriter`, `ImageWriter`, `DeskWriter`, `Color StyleWriter`):** Dropping a PDF, PostScript, image, or text file opens the Print dialog pre-targeted to that printer.
- **Center AfterTalk Hub node:** Dropping a Classic Mac disk image (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.image`) opens it in the Disk Image Browser (or offers read-only AppleShare sharing when File Sharing is running); dropping a classic archive (`.sit`, `.hqx`, `.bin`) opens the Archive Inspector; dropping regular files or folders copies them into your local shared AppleShare folder when File Sharing is active.
- **Non-droppable nodes:** Pure routers, local transport ports, and gateways never highlight as drop targets.

![Network Map in AfterTalk highlighting Quadra 800 with a Platinum focus halo and Upload to Quadra 800 placard during drag-and-drop](/AfterTalk/gui/light/network-map-drop.png)
![Network Map in AfterTalk highlighting Quadra 800 with a Platinum focus halo and Upload to Quadra 800 placard during drag-and-drop](/AfterTalk/gui/dark/network-map-drop.png)

*Dragging files directly onto a Classic Mac node on the live Network Map*

## Active AppleTalk LAN game lobbies

When a Classic Mac on your local network or behind a connected P2P peer advertises an active AppleTalk LAN game lobby (**Marathon**, **Marathon 2**, **Marathon Infinity**, **Bolo**, **Spectre Supreme**, **NetTrek**, **MazeWars+**, **Warcraft II**, **Myth**, **Strategic Conquest**, and more), AfterTalk surfaces a Platinum joystick icon in that Mac’s service row and runs a low-overhead background AppleTalk Echo Protocol (AEP) latency monitor (returning to 0% idle CPU whenever no lobbies are active):

- **Hover or Tab** over the joystick icon for a one-line Platinum tooltip showing the game title and zone (for example `Marathon 2 (Alice Lab)`).
- **Double-click** or press **⌘I** on any game host or P2P peer to inspect **Active Game Lobbies** alongside live AEP RTT, jitter, and lockstep stall cautions whenever latency or packet loss risks stalls.
- **Right-click** any game host to **Ping Host (AEP)…**, **Filter in Packet Monitor**, or **Invite Peer…**.

![Network Map in AfterTalk showing active AppleTalk LAN game lobbies with a Platinum joystick icon](/AfterTalk/gui/light/network-map-games.png)
![Network Map in AfterTalk showing active AppleTalk LAN game lobbies with a Platinum joystick icon](/AfterTalk/gui/dark/network-map-games.png)

*Network Map showing active LAN game lobbies (`Bolo` on Quadra 800 and `Marathon 2` on PowerBook G3)*

## Layout, zoom, context menu & keyboard navigation

- **Orientations:** Switch between **Top-Down** and **Left-to-Right** layouts using the bottom-left layout buttons or **View → Network Map Layout**.
- **Zoom & pan:** Use **Zoom Out (`-`)**, **Fit to Window (`0`)**, and **Zoom In (`+`)**, trackpad pinch-to-zoom, or **⌘/Ctrl + scroll**. Drag empty canvas space or two-finger scroll to pan, and double-click empty space to fit the map.
- **Clickable mini service icons:** Each node card displays frameless 14×14 service icons (File Sharing, Printing, Remote Control, Program Linking, LAN Game Lobbies, and hosted services). Click any mini icon to jump straight to that service’s primary action.
- **Capability-aware context menu:** Right-click any node (or press **Shift+F10** / **Menu**) for actions tailored to that device — including **Browse Files (AFP)**, **Remote Control**, **Pull Clipboard from Mac**, **Push Clipboard to Mac**, **Type Clipboard as Keystrokes**, **Print Document…**, **Ping (AEP Echo)…**, **Show in Packet Monitor**, and **Get Info**.
- **Keyboard navigation:** Move spatially across nodes at any tree depth with **↑ / ↓ / ← / →**, toggle collapse/expand on a selected router, bridge, or zone group with **Enter** or **Space**, cycle through nodes and clickable mini service icons with **Tab / Shift+Tab**, open the primary action with **Enter / ⌘O** (or **Space** on a focused service icon), open [Remote Computer Get Info](/AfterTalk/docs/chooser/#remote-computer-get-info-i) with **⌘I**, rescan with **⌘R**, and clear focus with **Escape**.
