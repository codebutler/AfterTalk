---
title: Connecting vintage Macs
description: Connect vintage Macs to AfterTalk over Ethernet, TashTalk USB LocalTalk, LocalTalk over UDP, AURP, or TCP/IP.
---

AfterTalk speaks every common way vintage Macs connect to a network, from physical Ethernet and LocalTalk cables to emulators and internet tunnels. You can enable more than one transport at a time in **Settings → Network**.

## Ethernet (EtherTalk)

Any vintage Mac with built-in Ethernet, a NuBus/PDS Ethernet card, or a SCSI-to-Ethernet adapter can connect directly to your modern computer or home switch over AppleTalk Phase 2 (EtherTalk).

1. Connect your vintage Mac and modern computer to the same Ethernet switch (or directly with an Ethernet cable). Make sure the switch does not filter multicast or non-IP Ethernet frames.
2. In AfterTalk, open **Settings → Network → Interfaces**. Leave **Automatically use all active interfaces** selected, or clear it and pick the exact wired Ethernet port.
3. On **macOS**, install and approve **AfterTalk Helper** under **Settings → Finder** (or click **Enable Helper** in Network settings). macOS restricts raw Ethernet packet access, and the Helper daemon provides it in the background without requiring `sudo`.
4. On **Linux**, `.deb` and Arch packages grant `cap_net_raw` and `cap_net_admin` automatically. If you built from source, run:

```bash
sudo setcap cap_net_raw,cap_net_admin=eip /path/to/aft
```

![Network Interfaces settings in AfterTalk showing automatic interface discovery across active Ethernet and virtual interfaces](/AfterTalk/gui/light/network-interfaces.png)
![Network Interfaces settings in AfterTalk showing automatic interface discovery across active Ethernet and virtual interfaces](/AfterTalk/gui/dark/network-interfaces.png)

*Network interface selection in Settings → Network → Interfaces*

On the vintage Mac, open **Apple menu → Control Panels → AppleTalk** and verify **Connect via** is set to **Ethernet**.

![Mac OS 9.2.2 AppleTalk control panel configured to connect via Ethernet](/AfterTalk/classic/appletalk-ethernet.png)

*Mac OS 9.2.2 AppleTalk control panel set to Ethernet*

In Terminal, pass your Ethernet interface with `--interface`:

```bash
aft talk discover --interface en0
```

## TashTalk USB LocalTalk

Vintage Macs without Ethernet — such as a Macintosh Plus, SE, Classic, PowerBook 100-series, or Apple IIgs — connect through their printer port using LocalTalk or PhoneNET cabling. A **TashTalk** USB adapter connects that LocalTalk network directly to a modern USB port.

AfterTalk talks to TashTalk directly over USB serial at 1,000,000 baud (8N1, RTS/CTS hardware flow control). No separate `tashtalkd` daemon or root privileges are required.

1. Plug the TashTalk adapter into your modern computer and connect it to the vintage Mac’s printer port using PhoneNET adapters and phone cable (with terminators at both ends).
2. On the vintage Mac, open the **Chooser** (or **AppleTalk** control panel) and confirm AppleTalk is active on the **Printer Port**.
3. In AfterTalk, open **Settings → Network → LocalTalk**, select **Enable TashTalk USB LocalTalk**, and pick the adapter under **USB Device**.

![Network LocalTalk settings in AfterTalk with LocalTalk over UDP and TashTalk USB LocalTalk enabled](/AfterTalk/gui/light/network-localtalk.png)
![Network LocalTalk settings in AfterTalk with LocalTalk over UDP and TashTalk USB LocalTalk enabled](/AfterTalk/gui/dark/network-localtalk.png)

*LocalTalk over UDP and TashTalk USB settings in Settings → Network*

From Terminal, pass the serial device path directly:

```bash
aft talk discover --serial-device /dev/cu.usbserial-FT1234
```

To let Macs on a LocalTalk cable see Ethernet Macs and servers, add both ports in [AppleTalk Router](/AfterTalk/docs/routing/).

## LocalTalk over UDP (LToUDP)

**LocalTalk over UDP** sends LocalTalk frames over standard UDP multicast (`239.192.76.84:1954`) with zero elevated privileges. It works out of the box with classic Mac and Apple IIgs emulators — including **Mini vMac**, **Snow**, and **GSport** — as well as **TashRouter**.

1. Enable LocalTalk over UDP in your emulator’s network settings.
2. In AfterTalk, open **Settings → Network → LocalTalk** and select **Enable LocalTalk over UDP**.

From Terminal, pass `--ltoudp`:

```bash
aft talk discover --ltoudp --all
```

## AURP and GlobalTalk

**AURP** (AppleTalk Update-Based Routing Protocol, UDP port `387`) tunnels AppleTalk networks over IP. Use it to connect with an [Apple Internet Router](https://macintoshgarden.org/apps/apple-internet-router), `jrouter`, or a **GlobalTalk** peer.

- In the desktop app, open **Settings → Router → AURP Tunnels**, add your remote peer’s hostname or IP address, and start the router. See [AppleTalk Router](/AfterTalk/docs/routing/) for zone and network-number setup.

![Router AURP Tunnels settings in AfterTalk showing a configured GlobalTalk peer over UDP port 387](/AfterTalk/gui/light/router-aurp.png)
![Router AURP Tunnels settings in AfterTalk showing a configured GlobalTalk peer over UDP port 387](/AfterTalk/gui/dark/router-aurp.png)

*AURP tunnel configuration in Settings → Router → AURP Tunnels*
- From Terminal, pass `--aurp` to any `aft talk`, `aft afp`, or `aft print` command:

```bash
aft talk discover --aurp router.example.com --all
```

To connect directly with another AfterTalk user without manual port forwarding or static IPs, use [Internet Peering](/AfterTalk/docs/peers/) instead.

## TCP/IP

Macs running **Mac OS 7.5 through 9** (with [Open Transport](https://macintoshgarden.org/apps/open-transport) and [AppleShare Client 3.7](https://macintoshgarden.org/apps/appleshare-client-372) or later) and **Mac OS X 10.0 through 10.6** can share files over standard TCP/IP on port `548`, without AppleTalk.

- In AfterTalk’s **Chooser**, click **Server Address…**, choose **TCP/IP**, and enter the Mac’s IP address or hostname.
- To let vintage Macs connect to AfterTalk’s shared folders over TCP/IP, select **Enable TCP/IP** under **Settings → AppleShare** (and optionally **Advertise via SLP** for Mac OS 8.5–9 Network Browser or **Advertise via Bonjour** for Mac OS X).

![Server Address dialog in AfterTalk configured to connect to a vintage Mac over TCP/IP on port 548](/AfterTalk/gui/light/server-address-tcp.png)
![Server Address dialog in AfterTalk configured to connect to a vintage Mac over TCP/IP on port 548](/AfterTalk/gui/dark/server-address-tcp.png)

*Connecting directly over TCP/IP from Chooser → Server Address…*

![Mac OS 9.2.2 TCP/IP control panel connected via Ethernet using DHCP](/AfterTalk/classic/tcpip-ethernet.png)

*Mac OS 9.2.2 TCP/IP control panel configured for Ethernet*

## Using Wi-Fi

Most Wi-Fi routers and access points drop raw EtherTalk frames, so AppleTalk discovery does not cross Wi-Fi natively — even when your vintage Mac and modern computer are on the same home network.

To run AppleTalk over Wi-Fi, tunnel it over IP with **AURP** (UDP port `387`):

1. Install [Apple Internet Router](https://macintoshgarden.org/apps/apple-internet-router) with the **AppleTalk/IP Wide Area Extension** on the vintage Mac, and configure it to peer with your modern computer’s IP address.
2. In AfterTalk, open **Settings → Router → AURP Tunnels**, add the vintage Mac’s IP address, and start the router (see [AppleTalk Router](/AfterTalk/docs/routing/)).

If you would rather skip router setup, bypass Wi-Fi by connecting the two computers directly with an Ethernet cable (or a cheap unmanaged Ethernet switch).

For Macs connected over a serial cable or modem, see [Dial-In](/AfterTalk/docs/dial-in/). To give a LocalTalk-only Mac an IP address over AppleTalk, see [MacIP](/AfterTalk/docs/dial-in/#macip). For every transport flag in Terminal (`--interface`, `--ltoudp`, `--serial-device`, `--aurp`), see [Common AppleTalk transport options](/AfterTalk/docs/cli/#common-appletalk-transport-options) in the [CLI reference](/AfterTalk/docs/cli/).
