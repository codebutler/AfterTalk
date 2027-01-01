---
title: Chooser
description: Browse AppleShare file servers, AppleTalk printers, remote control hosts, chat rooms, AppleTalk zones, Bonjour and SLP services, Saved Servers, and unified Remote Computer Get Info in AfterTalk’s Classic Mac Chooser.
---

AfterTalk’s **Chooser** (**⌘2**, or click the **Chooser** icon in the top-right segmented toggle) brings the classic Mac OS two-column Chooser experience into the main window directly beneath the unified 48×42 toolbar. Use it whenever you want a traditional zone-and-list browser for file servers, printers, remote computers, or chat rooms alongside Saved Servers and one-keystroke **Get Info (`⌘I`)**.

![AfterTalk Chooser showing AppleShare servers discovered on the network, AppleTalk zones, and saved servers](/AfterTalk/gui/light/chooser.png)
![AfterTalk Chooser showing AppleShare servers discovered on the network, AppleTalk zones, and saved servers](/AfterTalk/gui/dark/chooser.png)

*Classic Mac-inspired Chooser in AfterTalk*

## Four service views

Select a service icon in the top-left well to filter the right-hand browser:

- **AppleShare:** Lists every file server discovered across **AppleTalk NBP** (`AFPServer`), **Bonjour** (`_afpovertcp._tcp`), **SLPv1/v2** (Mac OS 8.5–9 Network Browser), and connected [Internet Peering](/AfterTalk/docs/peers/) peers under **On Network**, plus your bookmarked **Saved Servers** below. Double-click a server (or press **Enter**) to sign in and open its volumes in AfterTalk, macOS Finder (FSKit), or Linux FUSE 3.
- **Printers:** Lists discovered AppleTalk printers (`LaserWriter`, `ImageWriter`, `ImageWriter II`, `LQ`, `DeskWriter`, `EPSONLQ2`, `ColorStyleWriter6000`, `StyleWriter`, `LWSelect300`) with distinct vintage printer icons. Select a printer to query live PAP status, click **Print File…** to send a document, or right-click a LaserWriter to open [LaserWriter Utility](/AfterTalk/docs/printing/#laserwriter-utility-pap). A StyleWriter or LaserWriter 300 that a Mac shares is listed too. That Mac prints the file, so it must stay on.
- **Remote Control:** Merges all remote administration and scripting hosts across your active interfaces — **Apple Network Assistant / ARD** (`MLS 2.0` over AppleTalk DDP and IPv4 UDP `3283`), **Timbuktu Pro** (`Timbuktu Host` over AppleTalk and TCP/IP), and **Program Linking** (`PPCToolBox` and `eppc://` TCP `3031`) — with quick actions to **Observe**, **Control**, open **Program Linking**, send messages, lock screens, or add a host by IP.
- **Chat:** Lists the [chat rooms](/AfterTalk/docs/chat/) on your network, and the one of this computer. Double-click a room to join it.

![AfterTalk Chooser in Remote Control mode showing vintage Macs ready for Observe, Control, Program Linking, and administration](/AfterTalk/gui/light/remote.png)
![AfterTalk Chooser in Remote Control mode showing vintage Macs ready for Observe, Control, Program Linking, and administration](/AfterTalk/gui/dark/remote.png)

*Chooser switched to Remote Control*

## AppleTalk zones & multi-protocol discovery

- **Automatic AppleTalk Zones pane:** Matching authentic Classic Mac OS Chooser behavior, the left column automatically splits to display **AppleTalk Zones** whenever two or more zones exist on your network (from a local router, AURP tunnel, or connected Internet Peering friends). Click any zone to filter discovered services in that zone.
- **Combined discovery:** Under **Settings → Network**, enable any combination of **EtherTalk**, **TashTalk USB LocalTalk**, **LocalTalk over UDP**, **Bonjour**, and **SLPv1/v2** so servers from System 6 through Mac OS X appear side by side.
- **Direct connections (`⌘K`):** Click **Connect to Server…** on the top toolbar (or press **⌘K**) to connect directly to a TCP/IP hostname/IP (port `548`) or an AppleTalk `net.node.socket` address without waiting for discovery.

## Saved Servers

Save frequently used Macs (over AppleTalk or TCP/IP) with their transport, username, saved password, and last mounted volume:

- Right-click any discovered server in **Chooser → AppleShare** and choose **Save Server…**, or save directly from the login dialog.
- **Saved Servers** appear right below **On Network** in **Chooser → AppleShare**, and compatible TCP saved servers can also be picked directly in **Settings → AppleShare → Add… → Remote AFP Server…** to bridge a modern AFP-over-TCP server onto AppleTalk with zero host mounting, or imported directly into **Settings → Backups** for [Scheduled Backups](/AfterTalk/docs/file-sharing/#scheduled-incremental-backups).

## Remote Computer Get Info (`⌘I`)

Select any Classic Mac, file server, or printer in the **Chooser** (AppleShare, Printers, or Remote Control) or on the [Network Map](/AfterTalk/docs/network-map/) and press **`⌘I`** — or right-click and choose **Get Info** — to open AfterTalk’s unified Platinum Computer Get Info window.

Get Info progressively enriches each host concurrently across every protocol it speaks:

- **Identity & Network:** Host name, zone, AppleTalk `net.node`, transport fabric, AARP Ethernet MAC address with IEEE OUI vendor hint (Apple, Asante, Farallon, Dayna, QEMU, and more), active MacIP IPv4 lease, advertised TCP/IP addresses, and live AEP Echo ping RTT. Click the 32×32 host icon to customize its vintage hardware silhouette or reset to **Automatic**.
- **Services & Capabilities:** Multi-column Geneva list summarizing AFP `FPGetSrvrInfo` / `DSIGetStatus` (versions, UAMs, capabilities, and custom 32×32 `ICN#` server icon), Apple Network Assistant / ARD status, Timbuktu Pro `GetHostInfo`, Program Linking `IPCListPorts` running apps, active AppleTalk LAN game lobbies, and PAP printer status (including ImageWriter II/LQ 2-byte binary bitmask decoding and a quick link into LaserWriter Utility).
- **System & Software:** OS version, hardware model, CPU, RAM, display resolution and color depth, current user, frontmost application, screen lock state, startup disk, mounted volumes, and running processes — populated automatically from unauthenticated beacons (`0x01` / `0x23`) and optionally expanded via **Actions → Deep Probe…** (authenticated ANA `0x16` inventory or Classic Mac OS `Finder` Apple Events on stock System 7–9 Macs).

![Remote Computer Get Info window in AfterTalk showing Identity and Network, Services and Capabilities, and System and Software for a Classic Mac](/AfterTalk/gui/light/remote-get-info.png)
![Remote Computer Get Info window in AfterTalk showing Identity and Network, Services and Capabilities, and System and Software for a Classic Mac](/AfterTalk/gui/dark/remote-get-info.png)

*Unified Remote Computer Get Info (`⌘I`) aggregating multi-protocol host telemetry*

## Keyboard navigation

- **↑ / ↓ / Home / End:** Move through the active server, printer, or remote computer list.
- **Type-ahead:** Start typing any host name to jump straight to the matching row.
- **Enter / Return:** Connect to the selected AFP server, print to the selected printer, or open the primary remote action.
- **⌘I:** Open unified Remote Computer / Printer Get Info.
- **⌘1 / ⌘2:** Switch instantly between **Network Map** and **Chooser**.
- **⌘K:** Open **Connect to Server…**.
