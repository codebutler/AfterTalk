---
title: Connections
description: Connect vintage Macs over Ethernet, TashTalk USB LocalTalk, LocalTalk over UDP, or TCP/IP.
---

AfterTalk supports every common way vintage Macs connect to a local network — physical Ethernet, USB LocalTalk adapters, emulators, and TCP/IP. You can enable more than one transport at a time under **Settings → Network**.

## Computer name

Other computers see everything you share under one name: the file server, printers, NetBoot server, time server and dial-in server. It starts out as the name that your computer already has. To change it, open **Settings → Network → Networks** and edit **Computer Name**. A service that is on takes the new name the next time it starts.

Printers add their type to the name, such as `Studio LaserWriter`, and the NetBoot server adds `NetBoot`. Your name for [AfterTalk Peers](/AfterTalk/docs/peers/) is separate, because strangers may see it.

## Ethernet (EtherTalk)

Any vintage Mac with built-in Ethernet, a NuBus or PDS Ethernet card, or a SCSI-to-Ethernet adapter works directly over AppleTalk Phase 2 (EtherTalk).

1. Connect your vintage Mac and modern computer to the same unmanaged Ethernet switch, or directly to each other with an Ethernet cable.
2. On **macOS**, **Setup Assistant** installs the **AfterTalk Helper** automatically so AfterTalk can use physical Ethernet without `sudo`. On **Linux**, the `.deb` and Arch packages give Ethernet access to the members of the `aftertalk` group. Run `sudo usermod -aG aftertalk $USER` once, then log out and in again.
3. AfterTalk uses every network of your computer, also one you connect later. To keep it off a network, clear the checkbox beside it in **Settings → Network → Networks**. This applies to the Chooser and to all services.

![Network settings in AfterTalk with a checkbox for each Ethernet network and for LocalTalk over UDP](/AfterTalk/gui/light/network-interfaces.png)
![Network settings in AfterTalk with a checkbox for each Ethernet network and for LocalTalk over UDP](/AfterTalk/gui/dark/network-interfaces.png)

*The networks that AfterTalk uses, in Settings → Network*

4. On the vintage Mac, open **Apple menu → Control Panels → AppleTalk**, confirm **Connect via** is set to **Ethernet**, and open the **Chooser**.

![Mac OS 9.2.2 AppleTalk control panel configured to connect via Ethernet](/AfterTalk/classic/appletalk-ethernet.png)

*Mac OS 9.2.2 AppleTalk control panel set to Ethernet*

If either computer is on Wi-Fi, see [AppleTalk over Wi-Fi](/AfterTalk/docs/troubleshooting/#appletalk-over-wi-fi).

From Terminal, pass your Ethernet interface with `--interface`:

```bash
aft talk discover --interface en0
```

## TashTalk USB LocalTalk

Vintage Macs without Ethernet — such as a Macintosh Plus, SE, Classic, PowerBook 100-series, or Apple IIgs — connect through their printer port using LocalTalk or PhoneNET cabling. A **TashTalk** USB adapter plugs that LocalTalk chain straight into a modern USB port.

AfterTalk talks to TashTalk directly over USB serial (1,000,000 baud, 8N1, RTS/CTS) — no separate `tashtalkd` daemon or root privileges needed.

1. Plug the TashTalk adapter into your modern computer and connect it to the vintage Mac’s printer port using PhoneNET adapters, phone cable, and terminators at both ends.
2. On the vintage Mac, open the **Chooser** (or **AppleTalk** control panel) and confirm AppleTalk is active on the **Printer Port**.
3. In AfterTalk, open **Settings → Network → TashTalk**, select **Enable TashTalk USB LocalTalk**, and pick the adapter under **USB Device**.

![Network settings in AfterTalk with TashTalk USB LocalTalk enabled](/AfterTalk/gui/light/network-localtalk.png)
![Network settings in AfterTalk with TashTalk USB LocalTalk enabled](/AfterTalk/gui/dark/network-localtalk.png)

*LocalTalk over UDP and TashTalk USB settings in Settings → Network*

From Terminal, pass `--serial-device auto` (or omit `--serial-device` with `--transport tashtalk`) to use the only USB serial port. With several, `aft` lists them so you can choose, because a TashTalk adapter can't identify itself. Or specify the serial device path directly:

```bash
aft talk discover --serial-device auto
aft talk discover --serial-device /dev/cu.usbserial-FT1234
```

TashTalk connections automatically recover if the USB serial bridge is unplugged or reset, preserving your acquired LocalTalk node ID and 256-bit node bitmap, and exit cleanly on shutdown. For mixed Ethernet/LocalTalk hardware setups, AfterTalk’s L2/DDP Wire Doctor also tolerates BlueSCSI Wi-Fi DaynaPORT’s 4-byte-padded 802.3 LLC lengths, drops bogus Linux 6.9+ `0.0` source datagrams, and sends Extended DDP headers for LocalTalk NBP lookups to support ImageWriter LocalTalk Option cards.

To let Macs on a LocalTalk cable see Ethernet Macs and servers, add both ports in [AppleTalk Router](/AfterTalk/docs/routing/).

## LocalTalk over UDP (LToUDP)

**LocalTalk over UDP** sends LocalTalk frames over standard UDP multicast (`239.192.76.84:1954`) with zero special permissions. It works out of the box with classic Mac and Apple IIgs emulators — including **Mini vMac**, **Snow**, and **GSport** — as well as **TashRouter**.

1. Enable LocalTalk over UDP in your emulator’s network settings.
2. In AfterTalk, check that **LocalTalk over UDP** is on in **Settings → Network → Networks**.

From Terminal, pass `--ltoudp`:

```bash
aft talk discover --ltoudp --all
```

## UDP Ethernet (QEMU)

**UDP Ethernet** carries raw IEEE 802.3 EtherTalk Phase 2 frames inside unprivileged IPv4 UDP datagrams — matching QEMU’s `-netdev dgram` backend and `scripts/vm-lab/l2_hub.py` with zero `sudo`, zero `/dev/bpf`, and zero `vmnet`.

- Use `--interface udp://127.0.0.1:<port>` (or `udp-eth://127.0.0.1:<port>`) with any `aft talk`, `aft afp`, `aft print`, `aft ana`, or `aft timbuktu` command.
- To bridge a QEMU Classic Mac VM directly to **Internet Peering (P2P)**, physical **EtherTalk**, **LToUDP**, **TashTalk**, **ARAP**, or **AURP**, add a **UDP Ethernet (QEMU)** port in **Settings → Router → Ports** or pass `--port udp-eth://127.0.0.1:15000:110-115:QEMU` to `aft router start`.

## TCP/IP

Macs running **Mac OS 7.5 through 9** (with [Open Transport](https://macintoshgarden.org/apps/open-transport) and [AppleShare Client 3.7](https://macintoshgarden.org/apps/appleshare-client-372) or later) and **Mac OS X 10.0 through 10.6** can also share files over standard TCP/IP on port `548`, without AppleTalk.

- Click **Connect to Server…** (**⌘K**) on AfterTalk’s top toolbar, choose **TCP/IP**, and enter the Mac’s IP address or hostname.
- To let vintage Macs connect to AfterTalk’s shared folders over TCP/IP, select **Enable TCP/IP** under **Settings → AppleShare** (and optionally **Advertise via SLP** for Mac OS 8.5–9 Network Browser or **Advertise via Bonjour** for Mac OS X).

![Server Address dialog in AfterTalk configured to connect to a vintage Mac over TCP/IP on port 548](/AfterTalk/gui/light/server-address-tcp.png)
![Server Address dialog in AfterTalk configured to connect to a vintage Mac over TCP/IP on port 548](/AfterTalk/gui/dark/server-address-tcp.png)

*Connecting directly over TCP/IP from Connect to Server… (⌘K)*

![Mac OS 9.2.2 TCP/IP control panel connected via Ethernet using DHCP](/AfterTalk/classic/tcpip-ethernet.png)

*Mac OS 9.2.2 TCP/IP control panel configured for Ethernet*

## Connecting over the internet

- **[Internet Peering](/AfterTalk/docs/peers/):** Link your AppleTalk network directly to a friend’s over the internet with a single invite code — no port forwarding, static IP, or VPN required.
- **[AppleTalk Router (AURP & GlobalTalk)](/AfterTalk/docs/routing/#aurp-tunnels):** Tunnel AppleTalk over UDP port `387` to connect with [Apple Internet Router](https://macintoshgarden.org/apps/apple-internet-router), [jrouter](https://drjosh.dev/jrouter/), or [GlobalTalk](https://marchintosh.com/globaltalk.html) peers.

For Macs connected over a serial cable or modem, see [Dial-In](/AfterTalk/docs/dial-in/). To give a LocalTalk-only Mac an IP address over AppleTalk, see [MacIP](/AfterTalk/docs/dial-in/#macip). For every transport flag in Terminal (`--interface`, `--ltoudp`, `--serial-device`, `--aurp`), see [Common AppleTalk transport options](/AfterTalk/docs/cli/#common-appletalk-transport-options) in the [CLI reference](/AfterTalk/docs/cli/).
